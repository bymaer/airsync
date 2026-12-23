import Foundation
func as_pop(_ q: UnsafeMutablePointer<ASQueue>, _ out: UnsafeMutablePointer<Int16>, _ cap:UInt32) -> UInt32 {
    var peak:UInt32 = 0
    return out.withMemoryRebound(to:UInt8.self,capacity:Int(cap)*4) {
        as_encode(q,$0,cap,16,&peak)
    }
}
setbuf(stdout, nil)

let prefs = UserDefaults(suiteName: "AirSyncTests-" + UUID().uuidString)!
prefs.set(["spotify"], forKey: "mirrorApps")
prefs.set(false, forKey: "othersOnMac")
var rules = Routing(prefs)
precondition(rules.route("spotify") == .both && rules.route("browser") == .remote)
rules.overrides["browser"] = .local
rules.overrides["player"] = .remote
for fallback in Route.allCases {
    rules.fallback = fallback
    rules.save(prefs)
    let stored = Routing(prefs)
    precondition(stored.overrides == rules.overrides && stored.fallback == fallback)
    for id in ["spotify", "browser", "player", "unlisted"] {
        let captured = Route.allCases.filter { route in
            stored.members(route).contains(id) != (stored.fallback == route)
        }
        precondition(captured == [stored.route(id)])
    }
}
rules.overrides.removeValue(forKey: "browser")
precondition(rules.route("browser") == rules.fallback)
print("Routing tests passed")

import CoreAudio
import AVFoundation

var direct = Routing(prefs,direct:true)
precondition(direct.fallback == .local)
direct.overrides["radio"] = .remote
direct.save(prefs,direct:true)
precondition(Routing(prefs,direct:true).route("radio") == .remote)
precondition(Routing(prefs).overrides["radio"] == nil)
let profiles = DelayProfiles(defaults:prefs)
precondition(profiles.value("A","Home") == 1942)
profiles.save(2201,"A","Home")
profiles.save(2701,"B","Home")
precondition(profiles.value("A","Home") == 2201 && profiles.value("B","Home") == 2701)
precondition(profiles.value("A","Kitchen") == 1942)
print("PASS: profile isolation, migration and routing")

func exercise(_ local:Bool, _ second:Bool) {
    let n = 12000
    let channels = second ? 4 : 2
    let renderer = Renderer(sampleRate:48000,probe:false,others:false)
    let mix = DirectMix(rate:48000,local:local,second:second)
    renderer.directMix = mix
    renderer.mirror.delayFrames = 100
    var input = [Float](repeating:0,count:n*channels)
    var output = [Float](repeating:0,count:n*2)
    input[9000*channels] = 0.25
    if second { input[9000*channels+3] = 0.5 }
    input.withUnsafeMutableBytes { i in output.withUnsafeMutableBytes { o in
        var a = AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:UInt32(channels),mDataByteSize:UInt32(i.count),mData:i.baseAddress))
        var b = AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:2,mDataByteSize:UInt32(o.count),mData:o.baseAddress))
        renderer.render(&a,&b)
    }}
    precondition(output[9100*2] == (local ? 0.25 : 0))
    precondition(output.filter { $0 != 0 }.count == (local ? 1 : 0))
    precondition(output[9100*2+1] == 0 && output[9000*2] == 0)
    var remote = [Int16](repeating:0,count:2*n)
    precondition(as_pop(mix.queue,&remote,UInt32(n)) == n)
    precondition(remote[18000] == 8191 && remote[18001] == (second ? 16383 : 0))
}
exercise(true,true); exercise(true,false); exercise(false,false)
print("PASS: dual tap, local delay and remote-only isolation")
let rate = 48000
let gap = 1942 * 48
let mix = DirectMix(rate:Double(rate),local:true,second:false)
mix.ping(); mix.begin()
var heard = [Float](repeating:0,count:rate*4)
let n = 72000
for i in 0..<n { heard[i+2400] = mix.send(0,0,0,0) }
var remote = [Int16](repeating:0,count:2*n)
precondition(as_pop(mix.queue,&remote,UInt32(n)) == n)
for i in 0..<n { heard[i+2400+gap] += Float(remote[2*i])/65536 }
let measurement = analyse(heard,sampleRate:48000)!
precondition(abs(measurement.gapMs-1942)<0.1 && measurement.confidence>=6 && measurement.spreadMs<3)
precondition(combine([]) == nil && combine([1942,2500,3200]) == nil)
print("PASS: acoustic simulation",measurement.gapMs)

    for hz in [48000,44100,96000,192000] {
        let s = Stream(rate:hz)
        s.append(Data(count:hz*2))
        let item = AVPlayerItem(asset:s.asset)
        item.preferredForwardBufferDuration = 0.5
        let p = AVPlayer(playerItem:item)
        p.isMuted = true
        p.automaticallyWaitsToMinimizeStalling = false
        p.playImmediately(atRate:1)
        for _ in 0..<20 {
            s.append(Data(count:hz*4/10));RunLoop.main.run(until:Date(timeIntervalSinceNow:0.1))
        }
        print(hz, item.status.rawValue,item.currentTime().seconds,s.size,s.delivered,s.requests.map { $0.dataRequest?.currentOffset ?? -1},item.error as Any)
        precondition(item.status == .readyToPlay && item.currentTime().seconds > 0.5 && s.lost == 0)
        p.pause();p.replaceCurrentItem(with:nil);s.close()
    }

var fraction = 0.0
let frames = (0..<125).reduce(0) { n,_ in n + DirectPlayer.padding(rate:48000,elapsed:0.02,fraction:&fraction) }
precondition(frames == 120000)
precondition(DirectPlayer.padding(rate:48000,elapsed:12,fraction:&fraction)==2400)
let bridge = DirectPlayer()
bridge.player.isMuted = true
bridge.prepare(48000)
RunLoop.main.run(until: Date(timeIntervalSinceNow:2))
print("Worker warmup", bridge.playing, bridge.bufferedMS)
precondition(bridge.playing && bridge.bufferedMS < 850)
let realMix = DirectMix(rate:48000,local:true,second:false)
bridge.mix = realMix
for _ in 0..<90 {
    for _ in 0..<960 { _ = realMix.send(0.25,0.25,0,0) }
    RunLoop.main.run(until:Date(timeIntervalSinceNow:0.02))
}
print("Worker live", bridge.playing, bridge.bufferedMS)
precondition(bridge.playing && bridge.bufferedMS < 850)
precondition(bridge.outputPeak == 8191)
bridge.stop()
RunLoop.main.run(until:Date(timeIntervalSinceNow:0.2))
precondition(bridge.rate == 0 && !bridge.playing)

var estimate = QueueEstimate()
for value in [500, 3000, 4245, 4238] { estimate.observe(value,valid:true) }
precondition(estimate.stable == nil)
estimate.observe(4240,valid:true)
precondition(estimate.target(trim:0) == 4240)
profiles.saveTrim(12,"B","Home")
precondition(profiles.trim("A","Home") == 0 && profiles.trim("B","Other") == 0)
for value in [2183,2180,2181] { estimate.observe(value,valid:true) }
precondition(estimate.target(trim:profiles.trim("B","Home")) == 2193)
precondition(estimate.target(trim:4000) == nil)
estimate.observe(2180,valid:false)
precondition(estimate.stable == nil)
print("PASS: queue estimate, unstable input, device trim and fallback")

for hz in [44100,48000,96000] {
    let source = DirectMix(rate:Double(hz),local:true,second:false)
    var samples = [Int16](repeating:0,count:4)
    _ = source.send(0.5,-0.5,0,0)
    _ = source.send(-1,1,0,0)
    precondition(as_pop(source.queue,&samples,2) == 2)
    precondition(samples == [16383,-16383,-32767,32767])
}
print("PASS: fixed unity gain from first frame on both channels")

precondition(Engine.playbackPolicy(muted:true) == .muted)
precondition(Engine.playbackPolicy(muted:false) == .unmuted)
print("PASS: tap suppression policy and single delayed impulse")

var watchdog = QueueGuard()
precondition(watchdog.observe(ms:14540,now:1,fresh:true) == .wait)
precondition(watchdog.observe(ms:14540,now:2,fresh:false) == .wait)
for i in 3...5 {
    precondition(watchdog.observe(ms:14540,now:Double(i),fresh:true) == (i==5 ? .restart : .wait))
}
precondition(watchdog.observe(ms:2190,now:6,fresh:true) == .wait)
for i in 7...9 {
    precondition(watchdog.observe(ms:6200,now:Double(i),fresh:true) == (i==9 ? .disconnect : .wait))
}
for i in 72...74 {
    precondition(watchdog.observe(ms:6500,now:Double(i),fresh:true) == (i==74 ? .restart : .wait))
}
var drift = QueueEstimate()
for value in [2180,2190,2185] { drift.observe(value,valid:true) }
precondition(drift.correction(current:2203,initial:false,trim:0) == nil)
for value in [2650,2660,2656] { drift.observe(value,valid:true) }
precondition(drift.correction(current:2203,initial:false,trim:10) == 2666)
print("PASS: 14.54 s backlog, retry limits, stale samples, drift and jitter")

let ring = Stream(rate:48000)
let cap = ring.buffer.count
ring.writePCM(nil,count:cap-2)
ring.append(Data([1,2,3,4]))
precondition(ring.read(44+cap-2,44+cap+2) == Data([1,2]))
precondition(ring.read(44+cap,44+cap+2) == Data([3,4]))
ring.close()
let q = as_make()!
var chunk = [Int16](repeating:0,count:8192)
for _ in 0..<65 {
    for _ in 0..<4000 { as_push(q,0,0) }
    precondition(as_pop(q,&chunk,4000) == 4000)
}
for i in 0..<4000 { as_push(q,Float(i)/4096,-Float(i)/4096) }
precondition(as_pop(q,&chunk,4000) == 4000)
for i in 0..<4000 { precondition(chunk[2*i] == as_sample(Float(i)/4096) && chunk[2*i+1] == -chunk[2*i]) }
free(q)
print("PASS: wrapped PCM and WAV buffers")
let restart = DirectPlayer()
restart.player.isMuted = true
restart.prepare(48000)
RunLoop.main.run(until:Date(timeIntervalSinceNow:1.2))
weak var oldItem = restart.player.currentItem
restart.resetStream()
RunLoop.main.run(until:Date(timeIntervalSinceNow:2.0))
precondition(restart.playing && restart.bufferedMS < 900 && oldItem !== restart.player.currentItem)
restart.stop()
RunLoop.main.run(until:Date(timeIntervalSinceNow:0.3))
print("PASS: muted live player restart")

let duckTest = DirectMix(rate:48000,local:true,second:false)
duckTest.setDucking(true)
duckTest.begin()
for _ in 0..<10000 { _ = duckTest.send(0.4,0.4,0,0) }
precondition(duckTest.musicGain == DirectMix.quiet)
duckTest.ping()
duckTest.begin()
var top: Float = 0
for _ in 0..<72000 { top = max(top,abs(duckTest.send(0,0,0,0))) }
precondition(top <= 0.06001 && top > 0.059)
duckTest.setDucking(false)
duckTest.begin()
for _ in 0..<10000 { _ = duckTest.send(0.4,0.4,0,0) }
precondition(duckTest.musicGain == 1)
var weakTrain = heard
for i in 0..<n { weakTrain[i+2400+gap] *= 0.01 }
func erase(_ index:Int) {
    let a = 2400+gap+Int(chirpPattern[index]*Double(rate))
    for j in a..<(a+Int(chirpSeconds*Double(rate))) { weakTrain[j] = 0 }
}
erase(2)
let weakResult = analyse(weakTrain,sampleRate:48000,tolerateMiss:true)!
precondition(abs(weakResult.gapMs-1942)<0.2 && weakResult.gaps.count == 5 && weakResult.confidence >= 6)
erase(4)
let badResult = analyse(weakTrain,sampleRate:48000,tolerateMiss:true)
precondition(badResult == nil || badResult!.confidence < 6 || badResult!.spreadMs > 3)
print("PASS: music ducking and restoration, bounded chirps, weak train with one lost pulse, two misses rejected")

var recovery = StallRecovery()
precondition(recovery.canRetry(now:8))
precondition(!recovery.canRetry(now:17))
precondition(recovery.canRetry(now:69))
var starvation = InputGap()
precondition(starvation.padding(received:0,elapsed:0.032,rate:48000)==0)
precondition(starvation.padding(received:3072,elapsed:0.032,rate:48000)==0)
var totalPadding = 0
for _ in 0..<100 { totalPadding += starvation.padding(received:0,elapsed:0.032,rate:48000) }
precondition(totalPadding == 153600)
precondition(starvation.padding(received:1536,elapsed:0.032,rate:48000)==0)
let pausePlayer = DirectPlayer()
pausePlayer.player.isMuted = true
var faults = 0
pausePlayer.onFailure = { _ in faults += 1 }
pausePlayer.onStall = { faults += 1 }
pausePlayer.prepare(48000)
let pausedMix = DirectMix(rate:48000,local:true,second:false)
pausePlayer.mix = pausedMix
RunLoop.main.run(until:Date(timeIntervalSinceNow:18))
print("After 18s without callbacks",pausePlayer.playing,pausePlayer.bufferedMS,faults)
precondition(faults==0 && pausePlayer.playing && pausePlayer.bufferedMS < 1000)
for _ in 0..<50 {
    for _ in 0..<960 { _ = pausedMix.send(0.25,0.25,0,0) }
    RunLoop.main.run(until:Date(timeIntervalSinceNow:0.02))
}
precondition(pausePlayer.outputPeak==8191 && faults==0 && pausePlayer.playing)
pausePlayer.stop()
print("PASS: idle source, resume, bounded stall retry")

precondition(PCMDepth.saved(prefs) == .standard)
prefs.set(24,forKey:"airPCMDepth")
precondition(PCMDepth.saved(prefs) == .high)
prefs.set(32,forKey:"airPCMDepth")
precondition(PCMDepth.saved(prefs) == .standard)

// Verify sample precision beyond the 16-bit grid with Apple's own WAV decoder.
func checkDepth(_ depth: PCMDepth) throws {
    let source = DirectMix(rate:48000,local:true,second:false)
    let tiny:Float = 1/8388608
    for _ in 0..<512 {
        _ = source.send(tiny,-tiny,0,0)
        _ = source.send(1,-1,0,0)
    }
    let stream = Stream(rate:48000,depth:depth)
    defer { stream.close() }
    var raw = [UInt8](repeating:0,count:1024*depth.frameBytes)
    var peak:UInt32=0
    precondition(as_encode(source.queue,&raw,1024,Int32(depth.rawValue),&peak) == 1024)
    if depth == .high {
        precondition(Array(raw.prefix(12)) == [1,0,0,255,255,255,255,255,127,0,0,128] && peak == 8388608)
    } else {
        precondition(Array(raw.prefix(4)) == [0,0,0,0] && peak == 32767)
    }
    stream.append(Data(raw))
    var file = stream.header
    func patch(_ offset:Int,_ value:Int) {
        var bytes = UInt32(value).littleEndian
        withUnsafeBytes(of:&bytes) { file.replaceSubrange(offset..<offset+4,with:$0) }
    }
    patch(4,36+raw.count); patch(40,raw.count)
    file.append(stream.read(44,stream.end))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".wav")
    defer { try? FileManager.default.removeItem(at:url) }
    try file.write(to:url)
    let decoder = try AVAudioFile(forReading:url)
    precondition(decoder.fileFormat.streamDescription.pointee.mBitsPerChannel == depth.rawValue)
    let decoded = AVAudioPCMBuffer(pcmFormat:decoder.processingFormat,frameCapacity:1024)!
    try decoder.read(into:decoded)
    let channels = decoded.floatChannelData!
    let expected:Float = depth == .high ? tiny : 0
    precondition(decoded.frameLength == 1024 && channels[0][0] == expected && channels[1][0] == -expected)
    print("PASS: WAV decoded",depth.rawValue,channels[0][0],channels[1][0])
}
try checkDepth(.standard)
try checkDepth(.high)
let hiPlayer = DirectPlayer()
hiPlayer.player.isMuted = true
for rate in [44100,48000] {
    hiPlayer.prepare(rate,depth:.high)
    RunLoop.main.run(until: Date(timeIntervalSinceNow:1.6))
    print("24-bit muted player",rate,hiPlayer.playing,hiPlayer.bufferedMS,hiPlayer.player.currentItem?.error as Any)
    precondition(hiPlayer.playing && hiPlayer.bufferedMS < 1000)
    let hiMix = DirectMix(rate:Double(rate),local:true,second:false)
    hiPlayer.mix = hiMix
    for _ in 0..<60 {
        for _ in 0..<(rate/50) { _ = hiMix.send(1/8388608,-1/8388608,0,0) }
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.02))
    }
    precondition(hiPlayer.outputPeak == 1 && hiPlayer.playing)
    hiPlayer.mix = nil
    hiPlayer.resetStream()
    RunLoop.main.run(until:Date(timeIntervalSinceNow:1.5))
    precondition(hiPlayer.playing && hiPlayer.depth == .high && hiPlayer.bufferedMS < 1000)
}
hiPlayer.prepare(48000,depth:.standard)
RunLoop.main.run(until:Date(timeIntervalSinceNow:1.5))
precondition(hiPlayer.playing && hiPlayer.depth == .standard)
hiPlayer.stop()
print("PASS: 24-bit live playback, recovery and 16-bit fallback")

func checkBass(rate:Int, bits:Int32) {
    let queue = as_make()!
    defer { free(queue) }
    var bass = ASBass()
    var bytes = [UInt8](repeating:0,count:1024*6)
    var peak:UInt32 = 0
    func measure(_ hz:Double,_ amplitude:Double,_ db:Float) -> Double {
        var energy = 0.0, original = 0.0
        for block in 0..<120 {
            for j in 0..<1024 {
                let x = Float(amplitude*sin(2*Double.pi*hz*Double(1024*block+j)/Double(rate)))
                as_push(queue,x,0)
                if block>=100 { original += Double(x*x) }
            }
            precondition(as_encode_eq(queue,&bytes,1024,bits,&peak,&bass,Int32(rate),db)==1024)
            if db>0 { precondition(peak <= (bits==16 ? 32441 : 8304730)) }
            let width = Int(bits)/8
            for i in stride(from:0,to:1024*width*2,by:2*width) {
                for j in 0..<width { precondition(bytes[i+width+j]==0) }
                if block<100 { continue }
                var v=Int(Int8(bitPattern:bytes[i+width-1]))
                for j in (0..<(width-1)).reversed() { v=v*256+Int(bytes[i+j]) }
                let y=Double(v)/(bits==16 ? 32767 : 8388608)
                energy += y*y
            }
        }
        return 10*log10(energy/original)
    }
    let low=measure(60,0.2,6), mid=measure(1000,0.2,6), high=measure(8000,0.2,6)
    precondition((5.1...5.5).contains(low) && abs(mid)<0.2 && abs(high)<0.01)
    _=measure(60,1,6)
    let off=measure(60,0.2,0)
    precondition(abs(off)<0.01 && bass.amount==0 && bass.reduction==0)
    print("PASS: bass, mids, treble, limiter, bypass",rate,bits,low,mid,high,off)
}
checkBass(rate:44100,bits:16)
checkBass(rate:48000,bits:24)
do {
    var state = ASBass()
    let q = as_make()!
    defer { free(q) }
    var data = [UInt8](repeating:0,count:4096)
    var peak:UInt32=0
    for i in 0..<90 {
        for _ in 0..<1024 { as_push(q,1,-1) }
        precondition(as_encode_eq(q,&data,1024,16,&peak,&state,48000,i<10 ? 6 : 0)==1024)
    }
    precondition(peak==32767 && state.amount==0 && state.reduction==0)
    print("PASS: restore unity at sustained full scale")
}
