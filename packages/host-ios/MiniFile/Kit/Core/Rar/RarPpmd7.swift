// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
// PPMd7 (PPMd var.H) codec derived from libarchive/archive_ppmd7.c (Igor Pavlov / Dmitry Shkarin, public domain).
import Foundation

final class RarPpmd7: @unchecked Sendable {
  var readByte: () throws -> Int

  private var backingBuffer: RarWindowBuffer?
  private var base: UnsafeMutablePointer<UInt8>?
  private var baseCount = 0
  private var memSize = 0
  private var alignOffset = 0
  private var loUnit = 0
  private var hiUnit = 0
  private var textPtr = 0
  private var unitsStart = 0
  private var glueCount = 0

  private var minContext = 0
  private var maxContext = 0
  private var foundState = 0
  private var orderFall = 0
  var initEsc = 0
  private var prevSuccess = 0
  private var maxOrder = 0
  private var hiBitsFlag = 0
  private var runLength = 0
  private var initRL = 0

  private var indx2Units = [Int](repeating: 0, count: ppmdNumIndexes)
  private var units2Indx = [Int](repeating: 0, count: 128)
  private var freeList = [Int](repeating: 0, count: ppmdNumIndexes)
  private var ns2Indx = [Int](repeating: 0, count: 256)
  private var ns2BSIndx = [Int](repeating: 0, count: 256)
  private var hb2Flag = [Int](repeating: 0, count: 256)

  private var seeSumm = [Int](repeating: 0, count: 25 * 16)
  private var seeShift = [Int](repeating: 0, count: 25 * 16)
  private var seeCount = [Int](repeating: 0, count: 25 * 16)
  private var lastSeeIdx = -1

  private var binSumm = [Int](repeating: 0, count: 128 * 64)
  private var charMask = [Bool](repeating: false, count: 256)
  private var psStates = [Int](repeating: 0, count: 256)
  private var succPs = [Int](repeating: 0, count: ppmd7MaxOrder)

  private var rcRange: UInt64 = 0
  private var rcCode: UInt64 = 0
  private var rcLow: UInt64 = 0
  private var rcBottom: UInt64 = 0

  private(set) var isAllocated = false

  private static let ppmd7MinOrder = 2
  private static let ppmd7MaxOrder = 64
  private static let ppmdIntBits = 7
  private static let ppmdPeriodBits = 7
  private static let ppmdBinScale = 1 << (ppmdIntBits + ppmdPeriodBits)
  private static let ppmdN1 = 4
  private static let ppmdN2 = 4
  private static let ppmdN3 = 4
  private static let ppmdN4 = (128 + 3 - ppmdN1 - 2 * ppmdN2 - 3 * ppmdN3) / 4
  private static let ppmdNumIndexes = ppmdN1 + ppmdN2 + ppmdN3 + ppmdN4
  private static let unitSize = 12
  private static let maxFreq = 124
  private static let kTopValue: UInt64 = 1 << 24

  private static let initBinEsc: [Int] = [0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x64A1, 0x5ABC, 0x6632, 0x6051]
  private static let expEscape: [Int] = [25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2]

  init(readByte: @escaping () throws -> Int) {
    self.readByte = readByte
    var i = 0
    var k = 0
    while i < RarPpmd7.ppmdNumIndexes {
      var step = i >= 12 ? 4 : (i >> 2) + 1
      repeat {
        units2Indx[k] = i
        k += 1
        step -= 1
      } while step > 0
      indx2Units[i] = k
      i += 1
    }
    ns2BSIndx[0] = 0
    ns2BSIndx[1] = 2
    for j in 2..<11 { ns2BSIndx[j] = 4 }
    for j in 11..<256 { ns2BSIndx[j] = 6 }

    for j in 0..<3 { ns2Indx[j] = j }
    var m = 3
    k = 1
    for j in 3..<256 {
      ns2Indx[j] = m
      k -= 1
      if k == 0 {
        m += 1
        k = m - 2
      }
    }
    for j in 0..<0x40 { hb2Flag[j] = 0 }
    for j in 0x40..<0x100 { hb2Flag[j] = 8 }
  }

  deinit {
    backingBuffer?.close()
    backingBuffer = nil
    base = nil
  }

  func alloc(size: Int, maxMemoryBytes: Int64) throws {
    if size < RarPpmd7.unitSize {
      throw RarError.corrupt("PPMd memory size too small")
    }
    if Int64(size) > maxMemoryBytes {
      throw RarError.unsupported(
        "Dictionary too large for this device (\(RarWindowBuffer.formatSize(Int64(size))) requested, limit \(RarWindowBuffer.formatSize(maxMemoryBytes)))"
      )
    }
    if base == nil || memSize != size {
      let align = 4 - (size & 3)
      let total = align + size + RarPpmd7.unitSize
      if Int64(total) > maxMemoryBytes + Int64(RarPpmd7.unitSize) + 8 {
        throw RarError.unsupported(
          "Dictionary too large for this device (\(RarWindowBuffer.formatSize(Int64(total))) requested, limit \(RarWindowBuffer.formatSize(maxMemoryBytes)))"
        )
      }
      backingBuffer?.close()
      backingBuffer = nil
      base = nil
      baseCount = 0
      memSize = 0
      isAllocated = false
      let buf = try RarWindowBuffer.allocate(capacity: total)
      backingBuffer = buf
      base = buf.ptr
      baseCount = total
      alignOffset = align
      memSize = size
      isAllocated = true
    }
  }

  func initModel(order: Int) throws {
    maxOrder = max(RarPpmd7.ppmd7MinOrder, min(RarPpmd7.ppmd7MaxOrder, order))
    try restartModel()
  }

  func initRangeDecoder() throws -> Bool {
    rcLow = 0
    rcRange = 0xFFFF_FFFF
    rcCode = 0
    for _ in 0..<4 {
      let b = try readByte()
      if b < 0 { return false }
      rcCode = ((rcCode &<< 8) | UInt64(b & 0xFF)) & 0xFFFF_FFFF
    }
    rcBottom = 0x8000
    return rcCode < 0xFFFF_FFFF
  }

  @inline(__always)
  private func check(_ off: Int, _ len: Int) throws {
    if off < 0 || len < 0 || off > baseCount - len {
      throw RarError.corrupt("PPMd memory access out of bounds")
    }
  }

  @inline(__always)
  private func u8(_ off: Int) throws -> Int {
    guard let p = base, off >= 0 && off < baseCount else {
      throw RarError.corrupt("PPMd u8 out of bounds")
    }
    return Int(p[off])
  }

  @inline(__always)
  private func set8(_ off: Int, _ v: Int) throws {
    guard let p = base, off >= 0 && off < baseCount else {
      throw RarError.corrupt("PPMd set8 out of bounds")
    }
    p[off] = UInt8(truncatingIfNeeded: v)
  }

  @inline(__always)
  private func u16(_ off: Int) throws -> Int {
    guard let p = base, off >= 0 && off + 2 <= baseCount else {
      throw RarError.corrupt("PPMd u16 out of bounds")
    }
    return Int(p[off]) | (Int(p[off + 1]) &<< 8)
  }

  @inline(__always)
  private func set16(_ off: Int, _ v: Int) throws {
    guard let p = base, off >= 0 && off + 2 <= baseCount else {
      throw RarError.corrupt("PPMd set16 out of bounds")
    }
    p[off] = UInt8(truncatingIfNeeded: v)
    p[off + 1] = UInt8(truncatingIfNeeded: v &>> 8)
  }

  @inline(__always)
  private func u32(_ off: Int) throws -> Int {
    guard let p = base, off >= 0 && off + 4 <= baseCount else {
      throw RarError.corrupt("PPMd u32 out of bounds")
    }
    let val = UInt32(p[off])
      | (UInt32(p[off + 1]) &<< 8)
      | (UInt32(p[off + 2]) &<< 16)
      | (UInt32(p[off + 3]) &<< 24)
    return Int(Int32(bitPattern: val))
  }

  @inline(__always)
  private func set32(_ off: Int, _ v: Int) throws {
    guard let p = base, off >= 0 && off + 4 <= baseCount else {
      throw RarError.corrupt("PPMd set32 out of bounds")
    }
    p[off] = UInt8(truncatingIfNeeded: v)
    p[off + 1] = UInt8(truncatingIfNeeded: v &>> 8)
    p[off + 2] = UInt8(truncatingIfNeeded: v &>> 16)
    p[off + 3] = UInt8(truncatingIfNeeded: v &>> 24)
  }

  @inline(__always)
  private func stateSuccessor(_ s: Int) throws -> Int {
    let lo = try u16(s + 2)
    let hi = try u16(s + 4)
    let val = UInt32(lo) | (UInt32(hi) &<< 16)
    return Int(Int32(bitPattern: val))
  }

  @inline(__always)
  private func setStateSuccessor(_ s: Int, _ v: Int) throws {
    try set16(s + 2, v & 0xFFFF)
    try set16(s + 4, (v &>> 16) & 0xFFFF)
  }

  private func copyState(dst: Int, src: Int) throws {
    try check(dst, 6)
    try check(src, 6)
    guard let p = base else { throw RarError.corrupt("PPMd unallocated") }
    for k in 0..<6 { p[dst + k] = p[src + k] }
  }

  private func swapStates(_ a: Int, _ b: Int) throws {
    try check(a, 6)
    try check(b, 6)
    guard let p = base else { throw RarError.corrupt("PPMd unallocated") }
    for k in 0..<6 {
      let t = p[a + k]
      p[a + k] = p[b + k]
      p[b + k] = t
    }
  }

  private func mem12Copy(dst: Int, src: Int, numUnits: Int) throws {
    let n = numUnits * RarPpmd7.unitSize
    try check(dst, n)
    try check(src, n)
    guard let p = base else { throw RarError.corrupt("PPMd unallocated") }
    memmove(p + dst, p + src, n)
  }

  private func insertNode(_ node: Int, _ indx: Int) throws {
    guard indx >= 0 && indx < freeList.count else {
      throw RarError.corrupt("PPMd freelist index out of bounds")
    }
    try set32(node, freeList[indx])
    freeList[indx] = node
  }

  private func removeNode(_ indx: Int) throws -> Int {
    guard indx >= 0 && indx < freeList.count else {
      throw RarError.corrupt("PPMd freelist index out of bounds")
    }
    let node = freeList[indx]
    freeList[indx] = try u32(node)
    return node
  }

  private func splitBlock(_ ptr: Int, _ oldIndx: Int, _ newIndx: Int) throws {
    let nu = indx2Units[oldIndx] - indx2Units[newIndx]
    let tail = ptr + indx2Units[newIndx] * RarPpmd7.unitSize
    guard nu >= 1 && nu <= 128 else { throw RarError.corrupt("PPMd splitBlock bad nu") }
    var i = units2Indx[nu - 1]
    if indx2Units[i] != nu {
      i -= 1
      let k = indx2Units[i]
      try insertNode(tail + k * RarPpmd7.unitSize, nu - k - 1)
    }
    try insertNode(tail, i)
  }

  private func glueFreeBlocks() throws {
    let head = alignOffset + memSize
    var n = head
    glueCount = 255
    for i in 0..<RarPpmd7.ppmdNumIndexes {
      let nu = indx2Units[i]
      var next = freeList[i]
      freeList[i] = 0
      while next != 0 {
        let node = next
        try set32(node + 4, n)
        try set32(n + 8, node)
        n = node
        next = try u32(node)
        try set16(node, 0)
        try set16(node + 2, nu)
      }
    }
    try set16(head, 1)
    try set32(head + 4, n)
    try set32(n + 8, head)
    if loUnit != hiUnit {
      try set16(loUnit, 1)
    }
    while n != head {
      var nu = try u16(n + 2)
      while true {
        let node2 = n &+ nu &* RarPpmd7.unitSize
        if node2 < 0 || node2 + 12 > baseCount { break }
        let nu2 = try u16(node2 + 2)
        let combined = nu &+ nu2
        if (try u16(node2)) != 0 || combined >= 0x10000 { break }
        nu = combined
        let prev2 = try u32(node2 + 8)
        let next2 = try u32(node2 + 4)
        try set32(prev2 + 4, next2)
        try set32(next2 + 8, prev2)
        try set16(n + 2, nu)
      }
      n = try u32(n + 4)
    }
    n = try u32(head + 4)
    while n != head {
      var node = n
      let next = try u32(node + 4)
      var nu = try u16(node + 2)
      while nu > 128 {
        try insertNode(node, RarPpmd7.ppmdNumIndexes - 1)
        nu -= 128
        node += 128 * RarPpmd7.unitSize
      }
      if nu < 1 { throw RarError.corrupt("PPMd glue bad nu") }
      var i = units2Indx[nu - 1]
      if indx2Units[i] != nu {
        i -= 1
        let k = indx2Units[i]
        try insertNode(node + k * RarPpmd7.unitSize, nu - k - 1)
      }
      try insertNode(node, i)
      n = next
    }
  }

  private func allocUnitsRare(_ indx: Int) throws -> Int {
    if glueCount == 0 {
      try glueFreeBlocks()
      if freeList[indx] != 0 { return try removeNode(indx) }
    }
    var i = indx
    while true {
      i += 1
      if i == RarPpmd7.ppmdNumIndexes {
        let numBytes = indx2Units[indx] * RarPpmd7.unitSize
        glueCount -= 1
        if unitsStart - textPtr > numBytes {
          unitsStart -= numBytes
          return unitsStart
        } else {
          return 0
        }
      }
      if freeList[i] != 0 {
        let ret = try removeNode(i)
        try splitBlock(ret, i, indx)
        return ret
      }
    }
  }

  private func allocUnits(_ indx: Int) throws -> Int {
    guard indx >= 0 && indx < RarPpmd7.ppmdNumIndexes else {
      throw RarError.corrupt("PPMd allocUnits bad indx")
    }
    if freeList[indx] != 0 { return try removeNode(indx) }
    let numBytes = indx2Units[indx] * RarPpmd7.unitSize
    if numBytes <= hiUnit - loUnit {
      let ret = loUnit
      loUnit += numBytes
      return ret
    }
    return try allocUnitsRare(indx)
  }

  private func shrinkUnits(_ oldPtr: Int, _ oldNU: Int, _ newNU: Int) throws -> Int {
    guard oldNU >= 1 && oldNU <= 128 && newNU >= 1 && newNU <= 128 else {
      throw RarError.corrupt("PPMd shrinkUnits bad NU")
    }
    let i0 = units2Indx[oldNU - 1]
    let i1 = units2Indx[newNU - 1]
    if i0 == i1 { return oldPtr }
    if freeList[i1] != 0 {
      let ptr = try removeNode(i1)
      try mem12Copy(dst: ptr, src: oldPtr, numUnits: newNU)
      try insertNode(oldPtr, i0)
      return ptr
    }
    try splitBlock(oldPtr, i0, i1)
    return oldPtr
  }

  private func restartModel() throws {
    for i in 0..<freeList.count { freeList[i] = 0 }
    textPtr = alignOffset
    hiUnit = textPtr + memSize
    unitsStart = hiUnit - (memSize / 8 / RarPpmd7.unitSize) * 7 * RarPpmd7.unitSize
    loUnit = unitsStart
    glueCount = 0

    orderFall = maxOrder
    initRL = -(maxOrder < 12 ? maxOrder : 12) - 1
    runLength = initRL
    prevSuccess = 0

    hiUnit -= RarPpmd7.unitSize
    minContext = hiUnit
    maxContext = hiUnit
    try set32(minContext + 8, 0)
    try set16(minContext, 256)
    try set16(minContext + 2, 257)
    foundState = loUnit
    loUnit += (256 / 2) * RarPpmd7.unitSize
    try set32(minContext + 4, foundState)
    for i in 0..<256 {
      let s = foundState + i * 6
      try set8(s, i)
      try set8(s + 1, 1)
      try setStateSuccessor(s, 0)
    }
    for i in 0..<128 {
      for k in 0..<8 {
        let val16 = (RarPpmd7.ppmdBinScale - RarPpmd7.initBinEsc[k] / (i + 2)) & 0xFFFF
        var m = k
        while m < 64 {
          binSumm[i * 64 + m] = val16
          m += 8
        }
      }
    }
    for i in 0..<25 {
      for k in 0..<16 {
        let idx = i * 16 + k
        seeShift[idx] = RarPpmd7.ppmdPeriodBits - 4
        seeSumm[idx] = (5 * i + 10) &<< seeShift[idx]
        seeCount[idx] = 4
      }
    }
  }

  private func createSuccessors(skip: Bool) throws -> Int {
    var c = minContext
    let upBranch = try stateSuccessor(foundState)
    var numPs = 0
    if !skip {
      succPs[numPs] = foundState
      numPs += 1
    }
    let fSym = try u8(foundState)

    while (try u32(c + 8)) != 0 {
      c = try u32(c + 8)
      let s: Int
      if (try u16(c)) != 1 {
        var p = try u32(c + 4)
        var guardCount = 0
        while (try u8(p)) != fSym {
          p += 6
          guardCount += 1
          if guardCount > 256 { throw RarError.corrupt("PPMd symbol search overflow") }
        }
        s = p
      } else {
        s = c + 2
      }
      let successor = try stateSuccessor(s)
      if successor != upBranch {
        c = successor
        if numPs == 0 { return c }
        break
      }
      if numPs >= succPs.count { return 0 }
      succPs[numPs] = s
      numPs += 1
    }

    let upSym = try u8(upBranch)
    let upSucc = upBranch &+ 1
    let upFreq: Int
    if (try u16(c)) == 1 {
      upFreq = try u8(c + 3)
    } else {
      var s = try u32(c + 4)
      var guardCount = 0
      while (try u8(s)) != upSym {
        s += 6
        guardCount += 1
        if guardCount > 256 { throw RarError.corrupt("PPMd upSym search overflow") }
      }
      let cf = (try u8(s + 1)) - 1
      let s0 = (try u16(c + 2)) - (try u16(c)) - cf
      if 2 * cf <= s0 {
        upFreq = (1 + (5 * cf > s0 ? 1 : 0)) & 0xFF
      } else if s0 <= 0 {
        upFreq = 1
      } else {
        upFreq = (1 + (2 * cf + 3 * s0 - 1) / (2 * s0)) & 0xFF
      }
    }

    while numPs != 0 {
      let c1: Int
      if hiUnit != loUnit {
        hiUnit -= RarPpmd7.unitSize
        c1 = hiUnit
      } else if freeList[0] != 0 {
        c1 = try removeNode(0)
      } else {
        c1 = try allocUnitsRare(0)
        if c1 == 0 { return 0 }
      }
      try set16(c1, 1)
      try set8(c1 + 2, upSym)
      try set8(c1 + 3, upFreq)
      try setStateSuccessor(c1 + 2, upSucc)
      try set32(c1 + 8, c)
      numPs -= 1
      try setStateSuccessor(succPs[numPs], c1)
      c = c1
    }
    return c
  }

  private func updateModel() throws {
    var fSuccessor = try stateSuccessor(foundState)
    let fSym = try u8(foundState)
    let fFreq = try u8(foundState + 1)
    let minSuf = try u32(minContext + 8)
    if fFreq < RarPpmd7.maxFreq / 4 && minSuf != 0 {
      let c = minSuf
      if (try u16(c)) == 1 {
        let sFreq = try u8(c + 3)
        if sFreq < 32 { try set8(c + 3, sFreq + 1) }
      } else {
        var s = try u32(c + 4)
        if (try u8(s)) != fSym {
          var guardCount = 0
          repeat {
            s += 6
            guardCount += 1
            if guardCount > 256 { throw RarError.corrupt("PPMd updateModel search overflow") }
          } while (try u8(s)) != fSym
          if (try u8(s + 1)) >= (try u8(s - 5)) {
            try swapStates(s, s - 6)
            s -= 6
          }
        }
        let sf = try u8(s + 1)
        if sf < RarPpmd7.maxFreq - 9 {
          try set8(s + 1, sf + 2)
          try set16(c + 2, (try u16(c + 2)) + 2)
        }
      }
    }

    if orderFall == 0 {
      let next = try createSuccessors(skip: true)
      minContext = next
      maxContext = next
      if next == 0 {
        try restartModel()
        return
      }
      try setStateSuccessor(foundState, next)
      return
    }

    try set8(textPtr, fSym)
    textPtr += 1
    var successor = textPtr
    if textPtr >= unitsStart {
      try restartModel()
      return
    }

    if fSuccessor != 0 {
      if fSuccessor <= successor {
        let cs = try createSuccessors(skip: false)
        if cs == 0 {
          try restartModel()
          return
        }
        fSuccessor = cs
      }
      orderFall -= 1
      if orderFall == 0 {
        successor = fSuccessor
        if maxContext != minContext { textPtr -= 1 }
      }
    } else {
      try setStateSuccessor(foundState, successor)
      fSuccessor = minContext
    }

    let ns = try u16(minContext)
    let s0 = (try u16(minContext + 2)) - ns - ((try u8(foundState + 1)) - 1)
    var c = maxContext
    var loopGuard = 0
    while c != minContext {
      loopGuard += 1
      if loopGuard > RarPpmd7.ppmd7MaxOrder + 4 {
        throw RarError.corrupt("PPMd context chain overflow")
      }
      let ns1 = try u16(c)
      if ns1 != 1 {
        if (ns1 & 1) == 0 {
          let oldNU = ns1 &>> 1
          if oldNU < 1 || oldNU >= 128 { throw RarError.corrupt("PPMd oldNU out of bounds") }
          let i = units2Indx[oldNU - 1]
          if i != units2Indx[oldNU] {
            let ptr = try allocUnits(i + 1)
            if ptr == 0 {
              try restartModel()
              return
            }
            let oldPtr = try u32(c + 4)
            try mem12Copy(dst: ptr, src: oldPtr, numUnits: oldNU)
            try insertNode(oldPtr, i)
            try set32(c + 4, ptr)
          }
        }
        let oldSumm = try u16(c + 2)
        var summ = oldSumm + (2 * ns1 < ns ? 1 : 0)
        summ += (4 * ns1 <= ns && oldSumm <= 8 * ns1) ? 2 : 0
        try set16(c + 2, summ)
      } else {
        let s = try allocUnits(0)
        if s == 0 {
          try restartModel()
          return
        }
        try copyState(dst: s, src: c + 2)
        try set32(c + 4, s)
        var sf = try u8(s + 1)
        sf = sf < RarPpmd7.maxFreq / 4 - 1 ? (sf &<< 1) : (RarPpmd7.maxFreq - 4)
        try set8(s + 1, sf)
        try set16(c + 2, sf + initEsc + (ns > 3 ? 1 : 0))
      }
      let cSumm = try u16(c + 2)
      let cfRaw: Int64 = 2 * Int64(try u8(foundState + 1)) * (Int64(cSumm) + 6)
      let sfVal: Int64 = Int64(s0) + Int64(cSumm)
      let cf: Int64
      if cfRaw < 6 * sfVal {
        cf = 1 + (cfRaw > sfVal ? 1 : 0) + (cfRaw >= 4 * sfVal ? 1 : 0)
        try set16(c + 2, cSumm &+ 3)
      } else {
        cf = 4 + (cfRaw >= 9 * sfVal ? 1 : 0) + (cfRaw >= 12 * sfVal ? 1 : 0) + (cfRaw >= 15 * sfVal ? 1 : 0)
        try set16(c + 2, cSumm &+ Int(cf))
      }
      let st = (try u32(c + 4)) + ns1 * 6
      try setStateSuccessor(st, successor)
      try set8(st, try u8(foundState))
      try set8(st + 1, Int(cf))
      try set16(c, ns1 + 1)
      c = try u32(c + 8)
    }
    maxContext = fSuccessor
    minContext = fSuccessor
  }

  private func rescale() throws {
    let stats = try u32(minContext + 4)
    var s = foundState
    guard let p = base else { throw RarError.corrupt("PPMd unallocated") }
    try check(s, 6)
    let tmp0 = p[s]; let tmp1 = p[s + 1]; let tmp2 = p[s + 2]
    let tmp3 = p[s + 3]; let tmp4 = p[s + 4]; let tmp5 = p[s + 5]
    while s != stats {
      try copyState(dst: s, src: s - 6)
      s -= 6
    }
    try check(s, 6)
    p[s] = tmp0; p[s + 1] = tmp1; p[s + 2] = tmp2
    p[s + 3] = tmp3; p[s + 4] = tmp4; p[s + 5] = tmp5

    var escFreq = (try u16(minContext + 2)) - (try u8(s + 1))
    let adder = orderFall != 0 ? 1 : 0
    let f0 = ((try u8(s + 1)) + 4 + adder) &>> 1
    try set8(s + 1, f0)
    var sumFreq = f0

    let numStats = try u16(minContext)
    var i = numStats - 1
    if i > 0 {
      repeat {
        s += 6
        escFreq -= try u8(s + 1)
        let f = ((try u8(s + 1)) + adder) &>> 1
        try set8(s + 1, f)
        sumFreq += f
        if f > (try u8(s - 5)) {
          var s1 = s
          try check(s1, 6)
          let t0 = p[s1]; let t1 = p[s1 + 1]; let t2 = p[s1 + 2]
          let t3 = p[s1 + 3]; let t4 = p[s1 + 4]; let t5 = p[s1 + 5]
          while s1 != stats {
            let prevF = try u8(s1 - 5)
            guard f > prevF else { break }
            try copyState(dst: s1, src: s1 - 6)
            s1 -= 6
          }
          try check(s1, 6)
          p[s1] = t0; p[s1 + 1] = t1; p[s1 + 2] = t2
          p[s1 + 3] = t3; p[s1 + 4] = t4; p[s1 + 5] = t5
        }
        i -= 1
      } while i > 0
    }

    if (try u8(s + 1)) == 0 {
      var zeroCount = 0
      repeat {
        zeroCount += 1
        s -= 6
      } while (try u8(s + 1)) == 0
      escFreq += zeroCount
      let newNS = numStats - zeroCount
      try set16(minContext, newNS)
      if newNS == 1 {
        let tSym = try u8(stats)
        var tFreq = try u8(stats + 1)
        let tSucc = try stateSuccessor(stats)
        repeat {
          tFreq -= tFreq &>> 1
          escFreq = escFreq &>> 1
        } while escFreq > 1
        let idx = ((numStats + 1) &>> 1) - 1
        if idx < 0 || idx >= 128 { throw RarError.corrupt("PPMd rescale idx out of bounds") }
        try insertNode(stats, units2Indx[idx])
        foundState = minContext + 2
        try set8(foundState, tSym)
        try set8(foundState + 1, tFreq)
        try setStateSuccessor(foundState, tSucc)
        return
      }
      let n0 = (numStats + 1) &>> 1
      let n1 = (newNS + 1) &>> 1
      if n0 != n1 {
        try set32(minContext + 4, try shrinkUnits(stats, n0, n1))
      }
    }
    try set16(minContext + 2, sumFreq &+ escFreq &- (escFreq &>> 1))
    foundState = try u32(minContext + 4)
  }

  private func makeEscFreq(numMasked: Int) throws -> Int {
    let ns = try u16(minContext)
    let nonMasked = ns - numMasked
    if ns != 256 {
      guard nonMasked >= 1 && nonMasked <= 256 else {
        throw RarError.corrupt("PPMd nonMasked out of bounds")
      }
      let suf = try u32(minContext + 8)
      let sufNS = try u16(suf)
      let diffUnsigned = UInt32(bitPattern: Int32(truncatingIfNeeded: sufNS &- ns))
      let idx = ns2Indx[nonMasked - 1] * 16
        + (UInt64(nonMasked) < UInt64(diffUnsigned) ? 1 : 0)
        + 2 * ((try u16(minContext + 2)) < 11 * ns ? 1 : 0)
        + 4 * (numMasked > nonMasked ? 1 : 0)
        + hiBitsFlag
      if idx < 0 || idx >= seeSumm.count {
        throw RarError.corrupt("PPMd SEE index out of bounds")
      }
      lastSeeIdx = idx
      let r = seeSumm[idx] &>> seeShift[idx]
      seeSumm[idx] = (seeSumm[idx] &- r) & 0xFFFF
      return r == 0 ? 1 : r
    } else {
      lastSeeIdx = -1
      return 1
    }
  }

  private func updateSee(_ idx: Int) {
    guard idx >= 0 && idx < seeShift.count else { return }
    if seeShift[idx] < RarPpmd7.ppmdPeriodBits {
      seeCount[idx] -= 1
      if seeCount[idx] == 0 {
        seeSumm[idx] = (seeSumm[idx] &<< 1) & 0xFFFF
        seeCount[idx] = (3 &<< seeShift[idx]) & 0xFF
        seeShift[idx] += 1
      }
    }
  }

  private func nextContext() throws {
    let c = try stateSuccessor(foundState)
    if orderFall == 0 && c > textPtr {
      minContext = c
      maxContext = c
    } else {
      try updateModel()
    }
  }

  private func update1() throws {
    var s = foundState
    try set8(s + 1, (try u8(s + 1)) + 4)
    try set16(minContext + 2, (try u16(minContext + 2)) + 4)
    if (try u8(s + 1)) > (try u8(s - 5)) {
      try swapStates(s, s - 6)
      s -= 6
      foundState = s
      if (try u8(s + 1)) > RarPpmd7.maxFreq { try rescale() }
    }
    try nextContext()
  }

  private func update1_0() throws {
    prevSuccess = (2 * (try u8(foundState + 1)) > (try u16(minContext + 2))) ? 1 : 0
    runLength &+= prevSuccess
    try set16(minContext + 2, (try u16(minContext + 2)) + 4)
    let nf = (try u8(foundState + 1)) + 4
    try set8(foundState + 1, nf)
    if nf > RarPpmd7.maxFreq { try rescale() }
    try nextContext()
  }

  private func updateBin() throws {
    let f = try u8(foundState + 1)
    try set8(foundState + 1, f + (f < 128 ? 1 : 0))
    prevSuccess = 1
    runLength &+= 1
    try nextContext()
  }

  private func update2() throws {
    try set16(minContext + 2, (try u16(minContext + 2)) + 4)
    let nf = (try u8(foundState + 1)) + 4
    try set8(foundState + 1, nf)
    if nf > RarPpmd7.maxFreq { try rescale() }
    runLength = initRL
    try updateModel()
  }

  private func rcGetThreshold(_ total: UInt64) throws -> UInt64 {
    if total == 0 { throw RarError.corrupt("Invalid PPMd zero total frequency") }
    rcRange = (rcRange / total) & 0xFFFF_FFFF
    if rcRange == 0 { throw RarError.corrupt("Invalid PPMd zero range") }
    return ((rcCode &- rcLow) & 0xFFFF_FFFF) / rcRange
  }

  private func rcNormalize() throws {
    var iter = 0
    while true {
      iter += 1
      if iter > 32 { throw RarError.corrupt("PPMd range normalize loop") }
      if ((rcLow ^ ((rcLow &+ rcRange) & 0xFFFF_FFFF)) & 0xFFFF_FFFF) >= RarPpmd7.kTopValue {
        if rcRange >= rcBottom { break }
        rcRange = ((0 &- rcLow) & (rcBottom &- 1)) & 0xFFFF_FFFF
      }
      let b = try readByte()
      let byteVal: UInt64 = b < 0 ? 0 : UInt64(b & 0xFF)
      rcCode = ((rcCode &<< 8) | byteVal) & 0xFFFF_FFFF
      rcRange = (rcRange &<< 8) & 0xFFFF_FFFF
      rcLow = (rcLow &<< 8) & 0xFFFF_FFFF
    }
  }

  private func rcDecode(start: UInt64, size: UInt64) throws {
    rcLow = (rcLow &+ start &* rcRange) & 0xFFFF_FFFF
    rcRange = (rcRange &* size) & 0xFFFF_FFFF
    try rcNormalize()
  }

  private func rcDecodeBit(_ size0: UInt64) throws -> Int {
    let value = try rcGetThreshold(UInt64(RarPpmd7.ppmdBinScale))
    if value < size0 {
      try rcDecode(start: 0, size: size0)
      return 0
    } else {
      try rcDecode(start: size0, size: UInt64(RarPpmd7.ppmdBinScale) &- size0)
      return 1
    }
  }

  func decodeSymbol() throws -> Int {
    let nsInit = try u16(minContext)
    if nsInit != 1 {
      if nsInit == 0 || nsInit > 256 { throw RarError.corrupt("PPMd invalid NumStats") }
      var s = try u32(minContext + 4)
      let summ = UInt64(try u16(minContext + 2))
      let count = try rcGetThreshold(summ)
      var hiCnt = UInt64(try u8(s + 1))
      if count < hiCnt {
        try rcDecode(start: 0, size: hiCnt)
        foundState = s
        let sym = try u8(s)
        try update1_0()
        return sym
      }
      prevSuccess = 0
      var i = nsInit - 1
      if i > 0 {
        repeat {
          s += 6
          let sf = UInt64(try u8(s + 1))
          hiCnt &+= sf
          if hiCnt > count {
            try rcDecode(start: hiCnt &- sf, size: sf)
            foundState = s
            let sym = try u8(s)
            try update1()
            return sym
          }
          i -= 1
        } while i > 0
      }
      if count >= summ { return -2 }
      hiBitsFlag = hb2Flag[try u8(foundState)]
      try rcDecode(start: hiCnt, size: summ &- hiCnt)
      for j in 0..<256 { charMask[j] = true }
      charMask[try u8(s)] = false
      i = nsInit - 1
      if i > 0 {
        repeat {
          s -= 6
          charMask[try u8(s)] = false
          i -= 1
        } while i > 0
      }
    } else {
      let suf = try u32(minContext + 8)
      let row = max(0, min(127, (try u8(minContext + 3)) - 1))
      hiBitsFlag = hb2Flag[try u8(foundState)]
      let sufNS = max(0, min(255, (try u16(suf)) - 1))
      let rlBit = (Int(UInt32(bitPattern: Int32(truncatingIfNeeded: runLength)) &>> 26)) & 0x20
      let col = prevSuccess
        + ns2BSIndx[sufNS]
        + hiBitsFlag
        + 2 * hb2Flag[try u8(minContext + 2)]
        + rlBit
      let probIdx = row * 64 + (col & 63)
      var prob = binSumm[probIdx]
      if (try rcDecodeBit(UInt64(prob))) == 0 {
        prob = (prob &+ (1 &<< RarPpmd7.ppmdIntBits) &- ppmdGetMean(prob)) & 0xFFFF
        binSumm[probIdx] = prob
        foundState = minContext + 2
        let sym = try u8(foundState)
        try updateBin()
        return sym
      }
      prob = (prob &- ppmdGetMean(prob)) & 0xFFFF
      binSumm[probIdx] = prob
      initEsc = RarPpmd7.expEscape[(prob &>> 10) & 15]
      for j in 0..<256 { charMask[j] = true }
      charMask[try u8(minContext + 2)] = false
      prevSuccess = 0
    }

    var escLoopGuard = 0
    while true {
      escLoopGuard += 1
      if escLoopGuard > 256 { throw RarError.corrupt("PPMd escape loop overflow") }
      let numMasked = try u16(minContext)
      repeat {
        orderFall += 1
        let suf = try u32(minContext + 8)
        if suf == 0 { return -1 }
        minContext = suf
      } while (try u16(minContext)) == numMasked

      var hiCnt: UInt64 = 0
      var s = try u32(minContext + 4)
      var i = 0
      let curNS = try u16(minContext)
      let num = curNS - numMasked
      if num <= 0 || num > 256 { throw RarError.corrupt("PPMd invalid escape num") }
      var scanGuard = 0
      while i != num {
        scanGuard += 1
        if scanGuard > 256 { throw RarError.corrupt("PPMd escape scan overflow") }
        let sym = try u8(s)
        if charMask[sym] {
          hiCnt &+= UInt64(try u8(s + 1))
          psStates[i] = s
          i += 1
        }
        s += 6
      }

      var freqSum = UInt64(try makeEscFreq(numMasked: numMasked))
      let seeIdx = lastSeeIdx
      freqSum &+= hiCnt
      let count = try rcGetThreshold(freqSum)
      if count < hiCnt {
        var idx = 0
        var acc: UInt64 = 0
        while idx < i {
          let st = psStates[idx]
          let sf = UInt64(try u8(st + 1))
          acc &+= sf
          if acc > count {
            try rcDecode(start: acc &- sf, size: sf)
            updateSee(seeIdx)
            foundState = st
            let sym = try u8(st)
            try update2()
            return sym
          }
          idx += 1
        }
        return -2
      }
      if count >= freqSum { return -2 }
      try rcDecode(start: hiCnt, size: freqSum &- hiCnt)
      if seeIdx >= 0 && seeIdx < seeSumm.count {
        seeSumm[seeIdx] = (seeSumm[seeIdx] &+ Int(truncatingIfNeeded: freqSum)) & 0xFFFF
      }
      for k in stride(from: i - 1, through: 0, by: -1) {
        charMask[try u8(psStates[k])] = false
      }
    }
  }

  @inline(__always)
  private func ppmdGetMean(_ summ: Int) -> Int {
    (summ &+ (1 &<< (RarPpmd7.ppmdPeriodBits - 2))) &>> RarPpmd7.ppmdPeriodBits
  }
}
