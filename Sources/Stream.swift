import AVFoundation
import UniformTypeIdentifiers

enum PCMDepth: Int, CaseIterable {
    case standard = 16, high = 24
    var frameBytes: Int { rawValue / 8 * 2 }
    var scale: Double { Double(1 << (rawValue-1)) }
    static func saved(_ prefs:UserDefaults) -> Self {
        Self(rawValue:prefs.integer(forKey:"airPCMDepth")) ?? .standard
    }
}

// Virtual stereo WAV. The player's absolute byte offsets index a bounded PCM history.
// All methods run on a single serial queue. No network listener or on-disk audio.
final class Stream: NSObject, AVAssetResourceLoaderDelegate {
    let depth: PCMDepth
    let rate: Int
    var bytesPerSecond: Int { rate * depth.frameBytes }
    let size: Int
    var buffer: Data
    var end = 44
    var header = Data()
    var requests = [AVAssetResourceLoadingRequest]()
    var delivered = 0
    var lost = 0
    var asset: AVURLAsset!
    init(rate: Int, depth:PCMDepth = .standard, queue: DispatchQueue = .main) {
        self.rate = rate
        self.depth = depth
        let stride = depth.frameBytes
        // Keep RIFF below AVFoundation’s speculative read at byte 1,380,515,840.
        size = 44 + rate * stride * min(18000, 1_200_000_000 / (rate * stride))
        buffer = Data(count: rate * stride * 24)
        super.init()
        func put<T:FixedWidthInteger>(_ x:T) {
            var v = x.littleEndian
            withUnsafeBytes(of: &v) { header.append(contentsOf:$0) }
        }
        header.append(contentsOf:"RIFF".utf8); put(UInt32(size-8))
        header.append(contentsOf:"WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(2))
        put(UInt32(rate)); put(UInt32(rate*stride)); put(UInt16(stride)); put(UInt16(depth.rawValue))
        header.append(contentsOf:"data".utf8); put(UInt32(size-44))
        asset = AVURLAsset(url:URL(string:"airsync://live/\(UUID()).wav")!)
        asset.resourceLoader.setDelegate(self, queue:queue)
    }
    func resourceLoader(_ loader:AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource r:AVAssetResourceLoadingRequest) -> Bool {
        if let info = r.contentInformationRequest {
            info.contentType = UTType.wav.identifier
            info.contentLength = Int64(size)
            info.isByteRangeAccessSupported = true
        }
        requests.append(r); pump(); return true
    }
    func resourceLoader(_ loader:AVAssetResourceLoader, didCancel r:AVAssetResourceLoadingRequest) {
        requests.removeAll { $0 === r }
    }
    func append(_ data:Data) {
        data.withUnsafeBytes { writePCM($0.baseAddress,count:$0.count) }
    }
    // Copy directly into the circular history. A nil source writes silence.
    func writePCM(_ source:UnsafeRawPointer?, count:Int) {
        guard count > 0 else { return }
        precondition(count <= buffer.count)
        let i = (end-44) % buffer.count
        let n = min(count,buffer.count-i)
        buffer.withUnsafeMutableBytes { raw in
            let dst = raw.baseAddress!
            if let source {
                memcpy(dst+i,source,n)
                if n<count { memcpy(dst,source+n,count-n) }
            } else {
                memset(dst+i,0,n)
                if n<count { memset(dst,0,count-n) }
            }
        }
        end += count
        pump()
    }
    func read(_ pos:Int, _ limit:Int) -> Data {
        guard pos >= 0, pos < limit else { return Data() }
        if pos < 44 { return header.subdata(in:pos..<min(limit,44)) }
        // WAV readers may look for metadata at EOF before starting.
        if pos >= size-65536 && end < pos { return Data(count:limit-pos) }
        guard pos < end else { return Data() }
        if pos < end-buffer.count {
            lost += 1
            return Data(count:min(65536,min(limit,end-buffer.count)-pos))
        }
        let i = (pos-44) % buffer.count
        return buffer.subdata(in:i..<i+min(buffer.count-i,min(limit,end)-pos))
    }
    func pump() {
        requests.removeAll { r in
            if r.isCancelled || r.isFinished { return true }
            guard let d = r.dataRequest else { r.finishLoading(); return true }
            let limit = d.requestsAllDataToEndOfResource ? size : min(size,Int(d.requestedOffset)+d.requestedLength)
            while d.currentOffset < limit {
                guard !r.isCancelled, !r.isFinished else { return true }
                let before = d.currentOffset
                let piece = read(Int(d.currentOffset),limit)
                if piece.isEmpty { return false }
                delivered += piece.count
                d.respond(with:piece)
                if d.currentOffset <= before { return r.isCancelled || r.isFinished }
            }
            r.finishLoading(); return true
        }
    }
    func close() {
        asset.resourceLoader.setDelegate(nil,queue:nil)
        for r in requests where !r.isCancelled && !r.isFinished { r.finishLoading(with: URLError(.cancelled)) }
        requests.removeAll()
    }
}
