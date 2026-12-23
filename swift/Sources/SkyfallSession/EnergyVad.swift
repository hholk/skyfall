import Foundation
import SkyfallVoice

// ---------------------------------------------------------------------------
// EnergyVad — voice activity detector for the shared FluidAudio ASR path.
//
// Same contract as SherpaVad (SegmentDetector), so SpeechSegmenter keeps its
// lead-in, renewal and timings. No model or dylib is loaded: the shared ASR
// service on this Mac does the recognition, this only closes utterances after
// `silenceMs` of quiet once speech was heard.
// ---------------------------------------------------------------------------

final class EnergyVad: SegmentDetector {
    /// 20 ms at 16 kHz, the slice SpeechSegmenter feeds.
    private static let sliceSamples = 320
    /// At least 100 ms of sound before it counts as speech (Sherpa's default).
    private static let minSpeechSlices = 5
    private static let maxSpeechSamples = 30 * 16000
    /// Below this level nothing was said yet.
    private static let audible: Float = 0.004

    private let silenceSlices: Int
    private var pending = [Float]()
    private var position = 0

    private var segments: [(start: Int, samples: [Float])] = []
    private var speaking = false
    private var speechStart = 0
    private var buffered = [Float]()
    private var candidate = [Float]()
    private var candidateStart = 0
    private var loudSlices = 0
    private var quietSlices = 0
    private var loudest: Float = 0
    private var background: Float = 0.003
    private var backgroundStarted = false

    init(silenceMs: Double = 300) {
        let slices = Int((silenceMs / 1000.0) * 16000.0 / Double(Self.sliceSamples))
        silenceSlices = max(1, slices)
    }

    func accept(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        pending.append(contentsOf: samples)
        var offset = 0
        while offset + Self.sliceSamples <= pending.count {
            process(Array(pending[offset..<offset + Self.sliceSamples]))
            offset += Self.sliceSamples
        }
        if offset > 0 {
            pending.removeFirst(offset)
        }
    }

    private func process(_ slice: [Float]) {
        var sum: Float = 0
        for sample in slice { sum += sample * sample }
        let level = (sum / Float(slice.count)).squareRoot()
        let sliceStart = position
        position += slice.count

        if !backgroundStarted {
            background = level
            backgroundStarted = true
        }

        if !speaking {
            // Follow the room: down quickly, up slowly.
            background = level < background ? background + (level - background) * 0.3 : background * 1.003
            let threshold = max(Self.audible, background * 3.0)
            if level > threshold {
                if loudSlices == 0 {
                    candidateStart = sliceStart
                    candidate.removeAll(keepingCapacity: true)
                }
                candidate.append(contentsOf: slice)
                candidateStart = min(candidateStart, sliceStart)
                loudSlices += 1
                loudest = max(loudest, level)
                if loudSlices >= Self.minSpeechSlices {
                    speaking = true
                    speechStart = candidateStart
                    buffered = candidate
                    candidate.removeAll(keepingCapacity: false)
                    loudSlices = 0
                    quietSlices = 0
                }
            } else {
                candidate.removeAll(keepingCapacity: true)
                loudSlices = 0
                loudest = 0
            }
            return
        }

        buffered.append(contentsOf: slice)
        loudest = max(loudest, level)
        let quiet = level < loudest * 0.12
            || (level < background * 1.5 && loudest > background * 4)
            || level < 0.002
        if quiet {
            quietSlices += 1
        } else {
            quietSlices = 0
        }
        if quietSlices >= silenceSlices || buffered.count >= Self.maxSpeechSamples {
            closeSegment()
        }
    }

    private func closeSegment() {
        if !buffered.isEmpty {
            segments.append((start: speechStart, samples: buffered))
        }
        speaking = false
        buffered.removeAll(keepingCapacity: false)
        candidate.removeAll(keepingCapacity: false)
        loudSlices = 0
        quietSlices = 0
        loudest = 0
    }

    var hasSegment: Bool { !segments.isEmpty }

    var isSpeaking: Bool { speaking }

    func popSegment() -> (start: Int, samples: [Float])? {
        guard !segments.isEmpty else { return nil }
        return segments.removeFirst()
    }

    func flush() -> (start: Int, samples: [Float])? {
        guard speaking || !candidate.isEmpty else { return nil }
        if !speaking {
            speaking = true
            speechStart = candidateStart
            buffered = candidate
            candidate.removeAll(keepingCapacity: false)
        }
        defer {
            speaking = false
            buffered.removeAll(keepingCapacity: false)
            candidate.removeAll(keepingCapacity: false)
            loudSlices = 0
            quietSlices = 0
            loudest = 0
        }
        guard !buffered.isEmpty else { return nil }
        return (start: speechStart, samples: buffered)
    }

    func reset() {
        pending.removeAll(keepingCapacity: false)
        position = 0
        segments.removeAll(keepingCapacity: false)
        speaking = false
        speechStart = 0
        buffered.removeAll(keepingCapacity: false)
        candidate.removeAll(keepingCapacity: false)
        candidateStart = 0
        loudSlices = 0
        quietSlices = 0
        loudest = 0
        background = 0.003
        backgroundStarted = false
    }
}
