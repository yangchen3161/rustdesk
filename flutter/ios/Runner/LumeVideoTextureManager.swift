import Foundation
import Flutter
import CoreMedia
import CoreVideo
import VideoToolbox
import os

private let kLumeDecodeError: Int32 = -1
private let kLumeDecodeNeedMore: Int32 = 0
private let kLumeDecodeRendered: Int32 = 1
private let kLumeDecodeNeedKeyframe: Int32 = 2

private let kLumeCodecH264: Int32 = 1
private let kLumeCodecH265: Int32 = 2

private final class DecodeOutputBox {
  var pixelBuffer: CVPixelBuffer?
  var status: OSStatus = noErr
}

private func lumeVtOutputCallback(
  decompressionOutputRefCon: UnsafeMutableRawPointer?,
  sourceFrameRefCon: UnsafeMutableRawPointer?,
  status: OSStatus,
  infoFlags: VTDecodeInfoFlags,
  imageBuffer: CVImageBuffer?,
  presentationTimeStamp: CMTime,
  presentationDuration: CMTime
) {
  guard let refCon = sourceFrameRefCon else { return }
  let box = Unmanaged<DecodeOutputBox>.fromOpaque(refCon).takeUnretainedValue()
  box.status = status
  if status == noErr, let imageBuffer = imageBuffer {
    box.pixelBuffer = imageBuffer
  }
}

private final class LumeVideoTextureSurface: NSObject, FlutterTexture {
  let handle: UInt64
  private weak var textureRegistry: FlutterTextureRegistry?
  var textureId: Int64 = -1

  private let bufferLock: UnsafeMutablePointer<os_unfair_lock>
  private var latestPixelBuffer: CVPixelBuffer?

  private let decodeLock = NSLock()
  private var disposed = false

  // VideoToolbox state
  private var activeCodecType: Int32 = 0
  private var vtSession: VTDecompressionSession?
  private var formatDescription: CMVideoFormatDescription?
  private var activeVps: Data?
  private var activeSps: Data?
  private var activePps: Data?
  private var needsKeyframe: Bool = true
  private var avccBuffer = Data()

  // Pooled CVPixelBuffer for software-decoded BGRA frames (VP8/VP9/AV1)
  private var rgbaPool: CVPixelBufferPool?
  private var rgbaPoolWidth: Int32 = 0
  private var rgbaPoolHeight: Int32 = 0

  init(handle: UInt64, textureRegistry: FlutterTextureRegistry) {
    self.handle = handle
    self.textureRegistry = textureRegistry
    self.bufferLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    self.bufferLock.initialize(to: os_unfair_lock())
    super.init()
  }

  deinit {
    dispose()
    bufferLock.deinitialize(count: 1)
    bufferLock.deallocate()
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    os_unfair_lock_lock(bufferLock)
    let buf = latestPixelBuffer
    os_unfair_lock_unlock(bufferLock)
    guard let pixelBuffer = buf else {
      return nil
    }
    return Unmanaged.passRetained(pixelBuffer)
  }

  private func presentPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
    os_unfair_lock_lock(bufferLock)
    latestPixelBuffer = pixelBuffer
    os_unfair_lock_unlock(bufferLock)
    let tid = textureId
    if tid >= 0 {
      textureRegistry?.textureFrameAvailable(tid)
    }
  }

  func reset() {
    decodeLock.lock()
    defer { decodeLock.unlock() }
    invalidateSessionLocked()
    activeVps = nil
    activeSps = nil
    activePps = nil
    activeCodecType = 0
    needsKeyframe = true
  }

  func dispose() {
    decodeLock.lock()
    if disposed {
      decodeLock.unlock()
      return
    }
    disposed = true
    invalidateSessionLocked()
    rgbaPool = nil
    rgbaPoolWidth = 0
    rgbaPoolHeight = 0
    let tid = textureId
    textureId = -1
    let registry = textureRegistry
    textureRegistry = nil
    decodeLock.unlock()

    os_unfair_lock_lock(bufferLock)
    latestPixelBuffer = nil
    os_unfair_lock_unlock(bufferLock)

    if tid >= 0, let registry = registry {
      if Thread.isMainThread {
        registry.unregisterTexture(tid)
      } else {
        DispatchQueue.main.async {
          registry.unregisterTexture(tid)
        }
      }
    }
  }

  func presentRgba(
    data: UnsafePointer<UInt8>,
    len: Int,
    width: Int32,
    height: Int32,
    bytesPerRow: Int32
  ) -> Bool {
    decodeLock.lock()
    defer { decodeLock.unlock() }
    if disposed || width <= 0 || height <= 0 || bytesPerRow <= 0 {
      return false
    }
    let minRequired = Int(bytesPerRow) * Int(height)
    if len < minRequired {
      return false
    }

    if rgbaPool == nil || rgbaPoolWidth != width || rgbaPoolHeight != height {
      rgbaPool = createRgbaPool(width: width, height: height)
      rgbaPoolWidth = width
      rgbaPoolHeight = height
    }
    guard let pool = rgbaPool else {
      return false
    }

    var pixelBufferOpt: CVPixelBuffer?
    let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOpt)
    guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOpt else {
      return false
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    if let dstBase = CVPixelBufferGetBaseAddress(pixelBuffer) {
      let dstStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
      let srcStride = Int(bytesPerRow)
      let copyRowBytes = min(srcStride, dstStride, Int(width) * 4)
      if srcStride == dstStride {
        memcpy(dstBase, data, srcStride * Int(height))
      } else {
        let dstBytes = dstBase.assumingMemoryBound(to: UInt8.self)
        for row in 0..<Int(height) {
          memcpy(dstBytes.advanced(by: row * dstStride), data.advanced(by: row * srcStride), copyRowBytes)
        }
      }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

    presentPixelBuffer(pixelBuffer)
    return true
  }

  func decode(
    codecType: Int32,
    data: UnsafePointer<UInt8>,
    len: Int,
    outWidth: UnsafeMutablePointer<Int32>?,
    outHeight: UnsafeMutablePointer<Int32>?
  ) -> Int32 {
    decodeLock.lock()
    defer { decodeLock.unlock() }
    if disposed || len <= 0 {
      return kLumeDecodeError
    }

    if activeCodecType != codecType {
      invalidateSessionLocked()
      activeVps = nil
      activeSps = nil
      activePps = nil
      activeCodecType = codecType
      needsKeyframe = true
    }

    let buffer = UnsafeBufferPointer(start: data, count: len)
    let nalRanges = parseAnnexBNalRanges(buffer)
    if nalRanges.isEmpty {
      return kLumeDecodeNeedMore
    }

    var newVps: Data?
    var newSps: Data?
    var newPps: Data?
    var hasIdr = false
    var sliceRanges: [Range<Int>] = []
    sliceRanges.reserveCapacity(nalRanges.count)

    for range in nalRanges {
      guard range.lowerBound < range.upperBound else { continue }
      let firstByte = buffer[range.lowerBound]
      if codecType == kLumeCodecH264 {
        let nalType = firstByte & 0x1F
        switch nalType {
        case 7:
          newSps = Data(bytes: data.advanced(by: range.lowerBound), count: range.count)
        case 8:
          newPps = Data(bytes: data.advanced(by: range.lowerBound), count: range.count)
        case 6, 9, 12:
          continue
        case 5:
          hasIdr = true
          sliceRanges.append(range)
        default:
          sliceRanges.append(range)
        }
      } else if codecType == kLumeCodecH265 {
        let nalType = (firstByte >> 1) & 0x3F
        switch nalType {
        case 32:
          newVps = Data(bytes: data.advanced(by: range.lowerBound), count: range.count)
        case 33:
          newSps = Data(bytes: data.advanced(by: range.lowerBound), count: range.count)
        case 34:
          newPps = Data(bytes: data.advanced(by: range.lowerBound), count: range.count)
        case 35, 39, 40:
          continue
        case 19, 20, 21:
          hasIdr = true
          sliceRanges.append(range)
        default:
          if nalType <= 31 {
            sliceRanges.append(range)
          }
        }
      } else {
        return kLumeDecodeError
      }
    }

    var paramsChanged = false
    if let vps = newVps, vps != activeVps {
      activeVps = vps
      paramsChanged = true
    }
    if let sps = newSps, sps != activeSps {
      activeSps = sps
      paramsChanged = true
    }
    if let pps = newPps, pps != activePps {
      activePps = pps
      paramsChanged = true
    }

    if paramsChanged || vtSession == nil {
      if canCreateSessionLocked(codecType: codecType) {
        if !recreateSessionLocked(codecType: codecType) {
          return kLumeDecodeError
        }
        needsKeyframe = true
      }
    }

    if sliceRanges.isEmpty {
      return kLumeDecodeNeedMore
    }

    guard vtSession != nil, formatDescription != nil else {
      return kLumeDecodeNeedKeyframe
    }

    if needsKeyframe && !hasIdr {
      return kLumeDecodeNeedKeyframe
    }

    // Build AVCC/HVCC length-prefixed payload into reusable buffer.
    var totalPayloadBytes = 0
    for r in sliceRanges {
      totalPayloadBytes += 4 + r.count
    }
    avccBuffer.removeAll(keepingCapacity: true)
    avccBuffer.reserveCapacity(totalPayloadBytes)
    for r in sliceRanges {
      var bigLen = UInt32(r.count).bigEndian
      withUnsafeBytes(of: &bigLen) { avccBuffer.append(contentsOf: $0) }
      avccBuffer.append(data.advanced(by: r.lowerBound), count: r.count)
    }

    var result = decodeAvccLocked(outWidth: outWidth, outHeight: outHeight)
    if result == kLumeDecodeNeedKeyframe && hasIdr {
      // Session was likely invalidated across app backgrounding; recreate and retry IDR immediately.
      if recreateSessionLocked(codecType: codecType) {
        result = decodeAvccLocked(outWidth: outWidth, outHeight: outHeight)
      }
    }

    if result == kLumeDecodeRendered {
      needsKeyframe = false
    } else if result == kLumeDecodeNeedKeyframe {
      needsKeyframe = true
    }
    return result
  }

  private func decodeAvccLocked(
    outWidth: UnsafeMutablePointer<Int32>?,
    outHeight: UnsafeMutablePointer<Int32>?
  ) -> Int32 {
    guard let session = vtSession, let formatDesc = formatDescription else {
      return kLumeDecodeNeedKeyframe
    }
    let payloadLen = avccBuffer.count
    guard payloadLen > 0 else { return kLumeDecodeNeedMore }

    var blockBufferOpt: CMBlockBuffer?
    var status = CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault,
      memoryBlock: nil,
      blockLength: payloadLen,
      blockAllocator: kCFAllocatorDefault,
      customBlockSource: nil,
      offsetToData: 0,
      dataLength: payloadLen,
      flags: 0,
      blockBufferOut: &blockBufferOpt
    )
    guard status == kCMBlockBufferNoErr, let blockBuffer = blockBufferOpt else {
      return kLumeDecodeError
    }

    status = avccBuffer.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return OSStatus(-1) }
      return CMBlockBufferReplaceDataBytes(
        with: base,
        blockBuffer: blockBuffer,
        offsetIntoDestination: 0,
        dataLength: payloadLen
      )
    }
    guard status == kCMBlockBufferNoErr else {
      return kLumeDecodeError
    }

    var sampleBufferOpt: CMSampleBuffer?
    var sampleSize = payloadLen
    status = CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault,
      dataBuffer: blockBuffer,
      formatDescription: formatDesc,
      sampleCount: 1,
      sampleTimingEntryCount: 0,
      sampleTimingArray: nil,
      sampleSizeEntryCount: 1,
      sampleSizeArray: &sampleSize,
      sampleBufferOut: &sampleBufferOpt
    )
    guard status == noErr, let sampleBuffer = sampleBufferOpt else {
      return kLumeDecodeError
    }

    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dict,
        Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
      )
    }

    let box = DecodeOutputBox()
    let boxPtr = Unmanaged.passUnretained(box).toOpaque()
    var infoFlags = VTDecodeInfoFlags()
    status = VTDecompressionSessionDecodeFrame(
      session,
      sampleBuffer: sampleBuffer,
      flags: [],
      frameRefcon: boxPtr,
      infoFlagsOut: &infoFlags
    )

    if status == kVTInvalidSessionErr
      || status == kVTVideoDecoderMalfunctionErr
      || box.status == kVTInvalidSessionErr
      || box.status == kVTVideoDecoderMalfunctionErr
    {
      invalidateSessionLocked()
      return kLumeDecodeNeedKeyframe
    }

    if status != noErr || box.status != noErr {
      NSLog("[LumeVideo] VT decode failed: status=%d callback=%d", status, box.status)
      return kLumeDecodeError
    }

    guard let pixelBuffer = box.pixelBuffer else {
      return kLumeDecodeNeedMore
    }

    outWidth?.pointee = Int32(CVPixelBufferGetWidth(pixelBuffer))
    outHeight?.pointee = Int32(CVPixelBufferGetHeight(pixelBuffer))
    presentPixelBuffer(pixelBuffer)
    return kLumeDecodeRendered
  }

  private func canCreateSessionLocked(codecType: Int32) -> Bool {
    if codecType == kLumeCodecH264 {
      return activeSps != nil && activePps != nil
    } else if codecType == kLumeCodecH265 {
      return activeVps != nil && activeSps != nil && activePps != nil
    }
    return false
  }

  private func recreateSessionLocked(codecType: Int32) -> Bool {
    invalidateSessionLocked()

    var descOpt: CMVideoFormatDescription?
    var status: OSStatus = -1

    if codecType == kLumeCodecH264, let sps = activeSps, let pps = activePps {
      status = sps.withUnsafeBytes { spsRaw in
        pps.withUnsafeBytes { ppsRaw in
          guard let spsBase = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                let ppsBase = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            return OSStatus(-1)
          }
          let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
          let sizes: [Int] = [sps.count, pps.count]
          return CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: 2,
            parameterSetPointers: pointers,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: 4,
            formatDescriptionOut: &descOpt
          )
        }
      }
    } else if codecType == kLumeCodecH265,
              let vps = activeVps,
              let sps = activeSps,
              let pps = activePps
    {
      status = vps.withUnsafeBytes { vpsRaw in
        sps.withUnsafeBytes { spsRaw in
          pps.withUnsafeBytes { ppsRaw in
            guard let vpsBase = vpsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                  let spsBase = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                  let ppsBase = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
              return OSStatus(-1)
            }
            let pointers: [UnsafePointer<UInt8>] = [vpsBase, spsBase, ppsBase]
            let sizes: [Int] = [vps.count, sps.count, pps.count]
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
              allocator: kCFAllocatorDefault,
              parameterSetCount: 3,
              parameterSetPointers: pointers,
              parameterSetSizes: sizes,
              nalUnitHeaderLength: 4,
              extensions: nil,
              formatDescriptionOut: &descOpt
            )
          }
        }
      }
    }

    guard status == noErr, let formatDesc = descOpt else {
      NSLog("[LumeVideo] Failed to create CMVideoFormatDescription (codec=%d status=%d)", codecType, status)
      return false
    }

    let destinationAttrs: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
      kCVPixelBufferMetalCompatibilityKey: true,
    ]

    var callbackRecord = VTDecompressionOutputCallbackRecord(
      decompressionOutputCallback: lumeVtOutputCallback,
      decompressionOutputRefCon: nil
    )

    var sessionOpt: VTDecompressionSession?
    status = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      formatDescription: formatDesc,
      decoderSpecification: nil,
      imageBufferAttributes: destinationAttrs as CFDictionary,
      outputCallback: &callbackRecord,
      decompressionSessionOut: &sessionOpt
    )
    guard status == noErr, let session = sessionOpt else {
      NSLog("[LumeVideo] VTDecompressionSessionCreate failed: %d", status)
      return false
    }

    VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    self.formatDescription = formatDesc
    self.vtSession = session
    return true
  }

  private func invalidateSessionLocked() {
    if let session = vtSession {
      VTDecompressionSessionInvalidate(session)
      vtSession = nil
    }
    formatDescription = nil
  }

  private func createRgbaPool(width: Int32, height: Int32) -> CVPixelBufferPool? {
    let pixelBufferAttrs: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey: Int(width),
      kCVPixelBufferHeightKey: Int(height),
      kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
      kCVPixelBufferMetalCompatibilityKey: true,
    ]
    let poolAttrs: [CFString: Any] = [
      kCVPixelBufferPoolMinimumBufferCountKey: 3,
    ]
    var poolOpt: CVPixelBufferPool?
    let status = CVPixelBufferPoolCreate(
      kCFAllocatorDefault,
      poolAttrs as CFDictionary,
      pixelBufferAttrs as CFDictionary,
      &poolOpt
    )
    return status == kCVReturnSuccess ? poolOpt : nil
  }

  private func parseAnnexBNalRanges(_ buf: UnsafeBufferPointer<UInt8>) -> [Range<Int>] {
    let count = buf.count
    guard count >= 4 else { return [] }
    var ranges: [Range<Int>] = []
    var i = 0
    var nalStart = -1

    while i + 2 < count {
      var scLen = 0
      if buf[i] == 0 && buf[i + 1] == 0 {
        if buf[i + 2] == 1 {
          scLen = 3
        } else if i + 3 < count && buf[i + 2] == 0 && buf[i + 3] == 1 {
          scLen = 4
        }
      }
      if scLen > 0 {
        if nalStart >= 0 && i > nalStart {
          ranges.append(nalStart..<i)
        }
        i += scLen
        nalStart = i
      } else {
        i += 1
      }
    }
    if nalStart >= 0 && count > nalStart {
      ranges.append(nalStart..<count)
    }
    return ranges
  }
}

final class LumeVideoTextureManager {
  static let shared = LumeVideoTextureManager()

  private let lock = NSLock()
  private var nextHandle: UInt64 = 1
  private var surfaces: [UInt64: LumeVideoTextureSurface] = [:]
  private var channel: FlutterMethodChannel?
  private weak var textureRegistry: FlutterTextureRegistry?
  private var callbacksRegistered = false

  private init() {}

  func registerRustCallbacks() {
    lock.lock()
    let already = callbacksRegistered
    callbacksRegistered = true
    lock.unlock()
    if already { return }

    lume_ios_register_video_callbacks(
      lumeIosDecodeBridge,
      lumeIosPresentRgbaBridge,
      lumeIosResetBridge
    )
  }

  func attach(to registrar: FlutterPluginRegistrar) {
    attach(messenger: registrar.messenger(), textureRegistry: registrar.textures())
  }

  func attach(messenger: FlutterBinaryMessenger, textureRegistry: FlutterTextureRegistry) {
    registerRustCallbacks()
    self.textureRegistry = textureRegistry
    let methodChannel = FlutterMethodChannel(
      name: "com.orbilume.lumedesk/video_texture",
      binaryMessenger: messenger
    )
    methodChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "disposed", message: "Manager unavailable", details: nil))
        return
      }
      switch call.method {
      case "createTexture":
        if let created = self.createTexture() {
          result([
            "textureId": created.textureId,
            "handle": Int64(created.handle),
          ])
        } else {
          result(FlutterError(code: "no_registry", message: "Texture registry unavailable", details: nil))
        }
      case "disposeTexture":
        if let args = call.arguments as? [String: Any],
           let handleNum = args["handle"] as? NSNumber {
          self.disposeTexture(handle: handleNum.uint64Value)
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.channel = methodChannel
  }

  private func createTexture() -> (textureId: Int64, handle: UInt64)? {
    guard let registry = textureRegistry else { return nil }
    lock.lock()
    let handle = nextHandle
    nextHandle &+= 1
    if nextHandle == 0 { nextHandle = 1 }
    let surface = LumeVideoTextureSurface(handle: handle, textureRegistry: registry)
    let tid = registry.register(surface)
    surface.textureId = tid
    surfaces[handle] = surface
    lock.unlock()
    return (tid, handle)
  }

  private func disposeTexture(handle: UInt64) {
    lock.lock()
    let surface = surfaces.removeValue(forKey: handle)
    lock.unlock()
    surface?.dispose()
  }

  private func surface(for handle: UInt64) -> LumeVideoTextureSurface? {
    lock.lock()
    let s = surfaces[handle]
    lock.unlock()
    return s
  }

  fileprivate func decode(
    handle: UInt64,
    codecType: Int32,
    data: UnsafePointer<UInt8>?,
    len: Int,
    outWidth: UnsafeMutablePointer<Int32>?,
    outHeight: UnsafeMutablePointer<Int32>?
  ) -> Int32 {
    guard let data = data, let surface = surface(for: handle) else {
      return kLumeDecodeError
    }
    return surface.decode(
      codecType: codecType,
      data: data,
      len: len,
      outWidth: outWidth,
      outHeight: outHeight
    )
  }

  fileprivate func presentRgba(
    handle: UInt64,
    data: UnsafePointer<UInt8>?,
    len: Int,
    width: Int32,
    height: Int32,
    bytesPerRow: Int32
  ) -> Int32 {
    guard let data = data, let surface = surface(for: handle) else {
      return 0
    }
    return surface.presentRgba(
      data: data,
      len: len,
      width: width,
      height: height,
      bytesPerRow: bytesPerRow
    ) ? 1 : 0
  }

  fileprivate func reset(handle: UInt64) {
    surface(for: handle)?.reset()
  }
}

private func lumeIosDecodeBridge(
  surfaceHandle: UInt,
  codecType: Int32,
  data: UnsafePointer<UInt8>?,
  len: Int,
  outWidth: UnsafeMutablePointer<Int32>?,
  outHeight: UnsafeMutablePointer<Int32>?
) -> Int32 {
  return LumeVideoTextureManager.shared.decode(
    handle: UInt64(surfaceHandle),
    codecType: codecType,
    data: data,
    len: len,
    outWidth: outWidth,
    outHeight: outHeight
  )
}

private func lumeIosPresentRgbaBridge(
  surfaceHandle: UInt,
  data: UnsafePointer<UInt8>?,
  len: Int,
  width: Int32,
  height: Int32,
  bytesPerRow: Int32
) -> Int32 {
  return LumeVideoTextureManager.shared.presentRgba(
    handle: UInt64(surfaceHandle),
    data: data,
    len: len,
    width: width,
    height: height,
    bytesPerRow: bytesPerRow
  )
}

private func lumeIosResetBridge(surfaceHandle: UInt) {
  LumeVideoTextureManager.shared.reset(handle: UInt64(surfaceHandle))
}
