//
//  StreamSampleBufferPacker.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import CoreMedia
import Foundation

/// Converts Limelight Annex-B / AV1 video decode units into `CMVideoFormatDescription`
/// and `CMSampleBuffer` instances. Shared between the live Metal renderer and the
/// experimental HLS cinema pipeline.
final class StreamSampleBufferPacker {
    private static let nalLengthPrefixSize = 4

    private struct NaluIndex {
        var startOffset: Int
        var payloadStartOffset: Int
        var payloadSize: Int
        var threeByteHeader: Bool
    }

    private var parameterSetBuffers: [[UInt8]] = []

    /// Appends a stripped VPS/SPS/PPS parameter set NALU for the next IDR.
    func appendParameterSet(_ dataPtr: UnsafePointer<UInt8>, length: Int32) {
        guard length > 3 else { return }
        let startLen = (dataPtr[2] == 0x01) ? 3 : 4
        guard Int(length) > startLen else { return }
        let newData = Data(bytes: dataPtr + startLen, count: Int(length) - startLen)
        parameterSetBuffers.append([UInt8](newData))
    }

    func removeAllParameterSets(keepingCapacity: Bool = false) {
        parameterSetBuffers.removeAll(keepingCapacity: keepingCapacity)
    }

    /// Rebuilds the `CMVideoFormatDescription` from accumulated parameter sets (H.264/HEVC)
    /// or the sequence header OBU (AV1). Does not free `dataPtr`.
    func recreateFormatDescriptionForIDR(
        videoFormat: Int32,
        dataPtr: UnsafePointer<UInt8>,
        length: Int32,
        masteringDisplayColorVolume: Data?,
        contentLightLevelInfo: Data?
    ) -> CMVideoFormatDescription? {
        if (videoFormat & VIDEO_FORMAT_MASK_H264) != 0 {
            let desc = createH264FormatDescription()
            parameterSetBuffers.removeAll(keepingCapacity: true)
            return desc
        } else if (videoFormat & VIDEO_FORMAT_MASK_H265) != 0 {
            let desc = createHEVCFormatDescription(
                masteringDisplayColorVolume: masteringDisplayColorVolume,
                contentLightLevelInfo: contentLightLevelInfo
            )
            parameterSetBuffers.removeAll(keepingCapacity: true)
            return desc
        } else if (videoFormat & VIDEO_FORMAT_MASK_AV1) != 0 {
            parameterSetBuffers.removeAll(keepingCapacity: true)
            let frameData = Data(
                bytesNoCopy: UnsafeMutablePointer(mutating: dataPtr),
                count: Int(length),
                deallocator: .none
            )
            return createAV1FormatDescriptionForIDRFrame(
                frameData,
                masteringDisplayColorVolume: masteringDisplayColorVolume,
                contentLightLevelInfo: contentLightLevelInfo
            )
        } else {
            return nil
        }
    }

    /// Packs a `BUFFER_TYPE_PICDATA` decode buffer into a ready `CMSampleBuffer`.
    /// Always takes ownership of `dataPtr` (freeing it on failure or attaching its
    /// lifetime to the returned sample buffer's `CMBlockBuffer`).
    func createSampleBuffer(
        videoFormat: Int32,
        dataPtr: UnsafeMutablePointer<UInt8>,
        length: Int,
        formatDesc: CMVideoFormatDescription,
        presentationTime: CMTime,
        decodeTimeStamp: CMTime = .invalid,
        duration: CMTime = .invalid,
        isSyncFrame: Bool? = nil
    ) -> CMSampleBuffer? {
        var frameBlockBuffer: CMBlockBuffer?

        if (videoFormat & (VIDEO_FORMAT_MASK_H264 | VIDEO_FORMAT_MASK_H265)) != 0 {
            let nals = UnsafeMutableBufferPointer<UInt8>(start: dataPtr, count: length)
            frameBlockBuffer = annexBBufferToCMBlockBuffer(buffer: nals)
        } else {
            let statusDataBlock = CMBlockBufferCreateWithMemoryBlock(
                allocator: nil,
                memoryBlock: dataPtr,
                blockLength: length,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: length,
                flags: 0,
                blockBufferOut: &frameBlockBuffer
            )
            if statusDataBlock != kCMBlockBufferNoErr {
                print("CMBlockBufferCreateWithMemoryBlock failed: \(statusDataBlock)")
                free(dataPtr)
                return nil
            }
        }

        guard let frameBlockBuffer else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleTiming = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: decodeTimeStamp
        )
        var sampleSize = CMBlockBufferGetDataLength(frameBlockBuffer)
        let statusSample = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: frameBlockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &sampleTiming,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        if statusSample != noErr {
            print("CMSampleBufferCreate failed: \(statusSample)")
            return nil
        }
        if let isSyncFrame,
           let sampleBuffer,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(isSyncFrame ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(),
                Unmanaged.passUnretained(isSyncFrame ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_EarlierDisplayTimesAllowed).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanFalse).toOpaque()
            )
        }
        return sampleBuffer
    }

    // MARK: - Format Description Helpers

    private static func withParameterSetPointers<T>(
        _ sets: [[UInt8]],
        _ body: ([UnsafePointer<UInt8>], [Int]) -> T
    ) -> T {
        func recurse(
            _ index: Int,
            _ pointers: [UnsafePointer<UInt8>],
            _ sizes: [Int]
        ) -> T {
            guard index < sets.count else { return body(pointers, sizes) }
            return sets[index].withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else {
                    return recurse(index + 1, pointers, sizes)
                }
                return recurse(
                    index + 1,
                    pointers + [base],
                    sizes + [buffer.count]
                )
            }
        }
        return recurse(0, [], [])
    }

    private func createH264FormatDescription() -> CMVideoFormatDescription? {
        let sets = parameterSetBuffers
        guard !sets.isEmpty else { return nil }

        var formatDesc: CMFormatDescription?
        let status = Self.withParameterSetPointers(sets) { pointers, sizes in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: Int32(Self.nalLengthPrefixSize),
                formatDescriptionOut: &formatDesc
            )
        }
        if status != noErr {
            print("Failed to create H264 format description: \(status)")
            return nil
        }
        return formatDesc
    }

    private func createHEVCFormatDescription(
        masteringDisplayColorVolume: Data?,
        contentLightLevelInfo: Data?
    ) -> CMVideoFormatDescription? {
        let sets = parameterSetBuffers
        guard !sets.isEmpty else { return nil }

        let videoFormatParams = NSMutableDictionary()
        if let contentLightLevelInfo {
            videoFormatParams.setObject(
                contentLightLevelInfo,
                forKey: kCMFormatDescriptionExtension_ContentLightLevelInfo as NSString
            )
        }
        if let masteringDisplayColorVolume {
            videoFormatParams.setObject(
                masteringDisplayColorVolume,
                forKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume as NSString
            )
        }

        var formatDesc: CMFormatDescription?
        let status = Self.withParameterSetPointers(sets) { pointers, sizes in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: Int32(Self.nalLengthPrefixSize),
                extensions: videoFormatParams as CFDictionary,
                formatDescriptionOut: &formatDesc
            )
        }
        if status != noErr {
            print("Failed to create HEVC format description: \(status)")
            return nil
        }
        return formatDesc
    }

    private func createAV1FormatDescriptionForIDRFrame(
        _ frameData: Data,
        masteringDisplayColorVolume: Data?,
        contentLightLevelInfo: Data?
    ) -> CMVideoFormatDescription? {
        do {
            return try frameData.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> CMVideoFormatDescription in
                let mutableBuffer = UnsafeMutableBufferPointer<UInt8>(
                    mutating: buffer.bindMemory(to: UInt8.self)
                )
                return try CMVideoFormatDescriptionCreateFromAV1SequenceHeaderOBUWithAV1C(
                    mutableBuffer,
                    masteringDisplayColorVolume: masteringDisplayColorVolume,
                    contentLightLevelInfo: contentLightLevelInfo
                ) as CMVideoFormatDescription
            }
        } catch {
            print("AV1 format description creation failed: \(error)")
            return nil
        }
    }

    // MARK: - Annex-B -> Length-Prefixed CMBlockBuffer

    private func findNaluIndices(bufferBounded: UnsafeMutableBufferPointer<UInt8>) -> ([NaluIndex], Bool) {
        var eligibleForModifyInPlace = true
        guard bufferBounded.count >= 3 else {
            return ([], false)
        }

        var sequences = [NaluIndex]()
        let end = bufferBounded.count - 3
        var i = 0
        let buffer = Data(bytesNoCopy: bufferBounded.baseAddress!, count: bufferBounded.count, deallocator: .none)
        while i < end {
            if buffer[i + 2] > 1 {
                i += 3
            } else if buffer[i + 2] == 1 {
                if buffer[i + 1] == 0 && buffer[i] == 0 {
                    var index = NaluIndex(
                        startOffset: i,
                        payloadStartOffset: i + 3,
                        payloadSize: 0,
                        threeByteHeader: true
                    )
                    if index.startOffset > 0 && buffer[index.startOffset - 1] == 0 {
                        index.startOffset -= 1
                        index.threeByteHeader = false
                    } else {
                        eligibleForModifyInPlace = false
                    }

                    if !sequences.isEmpty {
                        sequences[sequences.count - 1].payloadSize =
                            index.startOffset - sequences.last!.payloadStartOffset
                    }
                    sequences.append(index)
                }
                i += 3
            } else {
                i += 1
            }
        }

        if !sequences.isEmpty {
            sequences[sequences.count - 1].payloadSize =
                bufferBounded.count - sequences.last!.payloadStartOffset
        }
        return (sequences, eligibleForModifyInPlace)
    }

    private func annexBBufferToCMBlockBuffer(buffer: UnsafeMutableBufferPointer<UInt8>) -> CMBlockBuffer? {
        let (naluIndices, eligibleForModifyInPlace) = findNaluIndices(bufferBounded: buffer)
        if eligibleForModifyInPlace {
            return annexBBufferToCMBlockBufferModifyInPlace(buffer: buffer, naluIndices: naluIndices)
        } else {
            return annexBBufferToCMBlockBufferWithCopy(buffer: buffer, naluIndices: naluIndices)
        }
    }

    private func annexBBufferToCMBlockBufferWithCopy(
        buffer: UnsafeMutableBufferPointer<UInt8>,
        naluIndices: [NaluIndex]
    ) -> CMBlockBuffer? {
        var err: OSStatus = 0
        defer { buffer.deallocate() }

        let blockBufferLength = buffer.count + naluIndices.filter(\.threeByteHeader).count
        guard let blockBuffer = try? CMBlockBuffer(length: blockBufferLength, flags: .assureMemoryNow) else {
            print("⚠️ Failed to allocate CMBlockBuffer (\(blockBufferLength) bytes) - dropping frame due to memory pressure")
            return nil
        }

        var contiguousBuffer: CMBlockBuffer!
        if !CMBlockBufferIsRangeContiguous(blockBuffer, atOffset: 0, length: 0) {
            err = CMBlockBufferCreateContiguous(
                allocator: nil,
                sourceBuffer: blockBuffer,
                blockAllocator: nil,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: 0,
                flags: 0,
                blockBufferOut: &contiguousBuffer
            )
            if err != 0 {
                print("CMBlockBufferCreateContiguous error")
                return nil
            }
        } else {
            contiguousBuffer = blockBuffer
        }

        var blockBufferSize = 0
        var dataPtr: UnsafeMutablePointer<Int8>!
        err = CMBlockBufferGetDataPointer(
            contiguousBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &blockBufferSize,
            dataPointerOut: &dataPtr
        )
        if err != 0 {
            print("CMBlockBufferGetDataPointer error")
            return nil
        }

        let pointer = UnsafeMutablePointer<UInt8>(OpaquePointer(dataPtr))!
        var offset = 0
        buffer.withUnsafeBytes { unsafeBytes in
            let bytes = unsafeBytes.bindMemory(to: UInt8.self).baseAddress!
            for index in naluIndices {
                pointer.advanced(by: offset).pointee = UInt8((index.payloadSize >> 24) & 0xFF)
                pointer.advanced(by: offset + 1).pointee = UInt8((index.payloadSize >> 16) & 0xFF)
                pointer.advanced(by: offset + 2).pointee = UInt8((index.payloadSize >> 8) & 0xFF)
                pointer.advanced(by: offset + 3).pointee = UInt8(index.payloadSize & 0xFF)
                offset += 4

                pointer.advanced(by: offset).update(
                    from: bytes.advanced(by: index.payloadStartOffset),
                    count: index.payloadSize
                )
                offset += index.payloadSize
            }
        }
        return contiguousBuffer
    }

    private func annexBBufferToCMBlockBufferModifyInPlace(
        buffer: UnsafeMutableBufferPointer<UInt8>,
        naluIndices: [NaluIndex]
    ) -> CMBlockBuffer? {
        var offset = 0
        let umrbp = UnsafeMutableRawBufferPointer(start: buffer.baseAddress, count: buffer.count)
        guard let bb = try? CMBlockBuffer(
            buffer: umrbp,
            deallocator: { _, _ in buffer.deallocate() },
            flags: .assureMemoryNow
        ) else {
            print("⚠️ Failed to create CMBlockBuffer from buffer (\(buffer.count) bytes) - dropping frame due to memory pressure")
            buffer.deallocate()
            return nil
        }

        let pointer = UnsafeMutablePointer<UInt8>(OpaquePointer(buffer.baseAddress!))!
        for index in naluIndices {
            pointer.advanced(by: offset + 0).pointee = UInt8((index.payloadSize >> 24) & 0xFF)
            pointer.advanced(by: offset + 1).pointee = UInt8((index.payloadSize >> 16) & 0xFF)
            pointer.advanced(by: offset + 2).pointee = UInt8((index.payloadSize >> 8) & 0xFF)
            pointer.advanced(by: offset + 3).pointee = UInt8(index.payloadSize & 0xFF)
            offset += 4 + index.payloadSize
        }
        return bb
    }
}
