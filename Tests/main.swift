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
var explicit = direct
explicit.overrides["unchanged"] = direct.fallback
precondition(explicit.sameOutputs(as:direct) && direct.sameOutputs(as:explicit))
explicit.overrides["unchanged"] = .remote
precondition(!explicit.sameOutputs(as:direct) && !direct.sameOutputs(as:explicit))
explicit = direct
explicit.fallback = .remote
precondition(!explicit.sameOutputs(as:direct))
print("PASS: redundant routing preferences preserve the active delay line")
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

// Keep the muted players off a speaker selected as system output: AirPlay needs
// seconds to start, and tests should not open a session on it.
let testOutput = defaultOutputIsAirPlay() ? outputDevices().first?.uid : nil
func mute(_ player: AVPlayer) {
    player.isMuted = true
    if let testOutput { player.audioOutputDeviceUniqueID = testOutput }
}
/// Run the main loop until `done`, at most `limit` seconds.
func wait(_ limit: Double, _ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow:limit)
    while Date() < end { if done() { return true }; RunLoop.main.run(until:Date(timeIntervalSinceNow:0.02)) }
    return done()
}
let healthyQueue = 3700...4900   // ms, QueueKeeper's band plus measurement noise

    for hz in [48000,44100,96000,192000] {
        let s = Stream(rate:hz)
        s.append(Data(count:hz*2))
        let item = AVPlayerItem(asset:s.asset)
        item.preferredForwardBufferDuration = QueueKeeper.readAhead
        let p = AVPlayer(playerItem:item)
        mute(p)
        p.automaticallyWaitsToMinimizeStalling = false
        p.playImmediately(atRate:1)
        for i in 0..<60 where i < 20 || item.currentTime().seconds <= 0.5 {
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
mute(bridge.player)
bridge.prepare(48000)
_ = wait(8) { bridge.playing && healthyQueue.contains(bridge.bufferedMS) }
print("Worker warmup", bridge.playing, bridge.bufferedMS)
precondition(bridge.playing && healthyQueue.contains(bridge.bufferedMS))
let realMix = DirectMix(rate:48000,local:true,second:false)
bridge.mix = realMix
for _ in 0..<90 {
    for _ in 0..<960 { _ = realMix.send(0.25,0.25,0,0) }
    RunLoop.main.run(until:Date(timeIntervalSinceNow:0.02))
}
print("Worker live", bridge.playing, bridge.bufferedMS)
precondition(bridge.playing && healthyQueue.contains(bridge.bufferedMS))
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

func tapPolicy(direct:Bool, solo:Bool) -> CATapMuteBehavior {
    CapturePlan(primary:CATapDescription(stereoMixdownOfProcesses: []), secondary:nil,
                probe:nil, outputUID:"test", directRate:direct ? 48000 : nil, solo:solo,
                delayMS:0, probeDelayMS:0, otherDelay:0).primaryPolicy
}
precondition(tapPolicy(direct:true,solo:false) == .mutedWhenTapped)
precondition(tapPolicy(direct:true,solo:true) == .muted)
precondition(tapPolicy(direct:false,solo:true) == .muted)
precondition(tapPolicy(direct:false,solo:false) == .unmuted)
print("PASS: Mac monitor stays audible until read, remote-only remains muted")

var watchdog = QueueGuard()
precondition(watchdog.observe(ms:14540,now:1,fresh:true) == .wait)
precondition(watchdog.observe(ms:14540,now:2,fresh:false) == .wait)
for i in 3...10 {
    precondition(watchdog.observe(ms:14540,now:Double(i),fresh:true) == (i==10 ? .restart : .wait))
}
precondition(watchdog.observe(ms:4300,now:11,fresh:true) == .wait)
for i in 12...19 {
    precondition(watchdog.observe(ms:6200,now:Double(i),fresh:true) == (i==19 ? .disconnect : .wait))
}
for i in 72...79 {
    precondition(watchdog.observe(ms:6500,now:Double(i),fresh:true) == (i==79 ? .restart : .wait))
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
mute(restart.player)
restart.prepare(48000)
RunLoop.main.run(until:Date(timeIntervalSinceNow:1.2))
precondition(restart.player.currentItem?.preferredForwardBufferDuration == QueueKeeper.readAhead)
weak var oldItem = restart.player.currentItem
restart.resetStream()
precondition(wait(8) { restart.playing && healthyQueue.contains(restart.bufferedMS) })
precondition(oldItem !== restart.player.currentItem)

// Halt the player behind AirSync's back, as macOS does over AirPlay. It must come back
// quickly in the same stream, with the same queue, and not count as a rebuild.
var rebuilds = 0
restart.onStall = { rebuilds += 1 }
for _ in 0..<2 {
    let session = restart.epoch, item = restart.player.currentItem
    restart.player.pause()
    let halted = Date(), from = item!.currentTime().seconds
    precondition(wait(5) { item!.currentTime().seconds > from + 0.1 })
    print("Resumed after", Date().timeIntervalSince(halted))
    RunLoop.main.run(until:Date(timeIntervalSinceNow:3))
    precondition(healthyQueue.contains(restart.bufferedMS) && restart.epoch == session && restart.player.currentItem === item && rebuilds == 0)
}
print("PASS: halted player resumes in place and keeps its queue", restart.bufferedMS)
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
for t in [8.0,17,26,35] { precondition(recovery.canRetry(now:t)) }
precondition(!recovery.canRetry(now:44))
precondition(recovery.canRetry(now:128) && !recovery.canRetry(now:129))

var keeper = QueueKeeper()
precondition((0..<9).allSatisfy { _ in keeper.correction(queue:2.3,moving:false) == 0 })
precondition([2.3,2.3,2.3].map { keeper.correction(queue:$0,moving:true) }.last! == QueueKeeper.target-2.3)
precondition([4.0,4.3,4.7,4.1].allSatisfy { keeper.correction(queue:$0,moving:true) == 0 })
keeper.reset()
precondition([9.3,9.3,9.3].map { keeper.correction(queue:$0,moving:true) }.last! == QueueKeeper.target-9.3)

// The observed failure: a halt reported by the player at 435.7 s.
var stall = StallWatch(now:100)
precondition(stall.step(now:107) == .none && stall.step(now:108.1) == .restart)   // never started
stall = StallWatch(now:100)
precondition(stall.observe(435.70,sampled:101) && stall.step(now:101.5) == .none)
stall.reportStall(now:102,confirmed:true)
precondition(stall.step(now:102) == .kick && stall.step(now:102.5) == .none)
precondition(!stall.observe(435.74,sampled:101.9) && stall.stalled)               // sampled before the halt
precondition(!stall.observe(435.74,sampled:102.3) && !stall.observe(435.74,sampled:102.6) && stall.stalled)
precondition(stall.step(now:104.9) == .none && stall.step(now:105) == .kick)
precondition(stall.observe(436.10,sampled:105.4) && !stall.stalled && stall.step(now:105.5) == .none)
precondition(stall.observe(440.9,sampled:109.9))
stall.reportStall(now:110,confirmed:true)
precondition(stall.step(now:115.9) != .restart && stall.step(now:116) == .restart)
// A frozen playhead without a report, as while choosing a speaker.
stall = StallWatch(now:200)
precondition(stall.observe(5,sampled:201) && stall.step(now:201.9) == .none && stall.step(now:202) == .resume)
stall.reportStall(now:202.5,confirmed:false)
precondition(stall.step(now:202.51) == .none && stall.step(now:205) == .kick)
stall.reportStall(now:205.3,confirmed:false)
precondition(stall.step(now:205.32) == .none)
precondition(stall.step(now:208.9) != .restart && stall.step(now:209.1) == .restart)
print("PASS: stall detection, retry pacing, queue correction")
var starvation = InputGap()
precondition(starvation.padding(received:0,elapsed:0.032,rate:48000)==0)
precondition(starvation.padding(received:3072,elapsed:0.032,rate:48000)==0)
var totalPadding = 0
for _ in 0..<100 { totalPadding += starvation.padding(received:0,elapsed:0.032,rate:48000) }
precondition(totalPadding == 153600)
precondition(starvation.padding(received:1536,elapsed:0.032,rate:48000)==0)
let pausePlayer = DirectPlayer()
mute(pausePlayer.player)
var faults = 0
pausePlayer.onFailure = { _ in faults += 1 }
pausePlayer.onStall = { faults += 1 }
pausePlayer.prepare(48000)
let pausedMix = DirectMix(rate:48000,local:true,second:false)
pausePlayer.mix = pausedMix
RunLoop.main.run(until:Date(timeIntervalSinceNow:18))
print("After 18s without callbacks",pausePlayer.playing,pausePlayer.bufferedMS,faults)
precondition(faults==0 && pausePlayer.playing && healthyQueue.contains(pausePlayer.bufferedMS))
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
mute(hiPlayer.player)
for rate in [44100,48000] {
    hiPlayer.prepare(rate,depth:.high)
    _ = wait(8) { hiPlayer.playing && healthyQueue.contains(hiPlayer.bufferedMS) }
    print("24-bit muted player",rate,hiPlayer.playing,hiPlayer.bufferedMS,hiPlayer.player.currentItem?.error as Any)
    precondition(hiPlayer.playing && healthyQueue.contains(hiPlayer.bufferedMS))
    let hiMix = DirectMix(rate:Double(rate),local:true,second:false)
    hiPlayer.mix = hiMix
    for _ in 0..<60 {
        for _ in 0..<(rate/50) { _ = hiMix.send(1/8388608,-1/8388608,0,0) }
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.02))
    }
    precondition(hiPlayer.outputPeak == 1 && hiPlayer.playing)
    hiPlayer.mix = nil
    hiPlayer.resetStream()
    precondition(wait(8) { hiPlayer.playing && healthyQueue.contains(hiPlayer.bufferedMS) } && hiPlayer.depth == .high)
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

var capture = CaptureWatch()
func repair(_ t:Int,_ peak:Float = 0, running:Bool = true, ready:Bool = true) -> Bool {
    capture.observe(now:Double(t), peak:peak, running:running, ready:ready)
}
for t in 0..<20 { precondition(!repair(t)) } // startup silence
for t in 20..<25 { precondition(!repair(t,0.2)) }
for t in 25..<45 { precondition(!repair(t,running:false)) } // paused source
for t in 45..<55 { precondition(!repair(t,0.000001)) } // quiet, not digital zero
for t in 55..<60 { precondition(!repair(t)) }
precondition(!repair(60,0.1))
for t in 61..<70 { precondition(!repair(t,ready:false)) } // calibration or player stall
for t in 70..<76 { precondition(!repair(t)) }
precondition(repair(76))
for t in 77..<165 { precondition(!repair(t)) } // no restart loop
for t in 165..<170 { precondition(!repair(t,0.4)) }
for t in 170..<176 { precondition(!repair(t)) }
precondition(!repair(200)) // no elapsed time inferred across a suspended timer
for t in 201..<206 { precondition(!repair(t)) }
precondition(repair(206))
for t in 207..<211 { precondition(!repair(t,0.3)) }
for t in 211..<230 { precondition(!repair(t)) } // rate limit
print("PASS: lost capture recovery, pause, quiet input, cooldown and rearming")

// Deliver a late permission response after Stop and another Send.
// A simulated audio device records lifecycle events on the serial worker.
func delayedStartTest() {
    let lane = CaptureLane()
    let entered = DispatchSemaphore(value:0)
    let release = DispatchSemaphore(value:0)
    let finished = DispatchSemaphore(value:0)
    var events = [String]()
    var delivered = [String]()
    func fake() -> CaptureDevice.Output {
        CaptureDevice.Output(renderer: Renderer(sampleRate:48000,probe:false,others:false), rate:48000)
    }
    lane.start(open:{
        precondition(!Thread.isMainThread)
        entered.signal()
        precondition(release.wait(timeout:.now()+4) == .success)
        events.append("first")
        return fake()
    },close:{ events.append("close1") },complete:{ _ in delivered.append("stale") })
    precondition(entered.wait(timeout:.now()+2) == .success)
    lane.stop()
    lane.start(open:{ events.append("second"); return fake() },
               close:{ events.append("close2"); finished.signal() },
               complete:{ r in
                   precondition(Thread.isMainThread && (try? r.get().rate) == 48000)
                   delivered.append("current")
               })
    release.signal()
    precondition(wait(3) { delivered.contains("current") })
    lane.stop()
    lane.stop()
    precondition(finished.wait(timeout:.now()+2) == .success)
    precondition(delivered == ["current"] && events == ["first","close1","second","close2"])
    var failed = false
    lane.start(open:{ throw CaptureError("simulated failure") },close:{},
               complete:{ result in if case .failure = result { failed = true } })
    precondition(wait(2) { failed })
    lane.stop()
}
delayedStartTest()
print("PASS: nonblocking start, Stop during permission, ordered restart and error delivery")

var monitor = SignalMonitor()
func signal(_ t:Int, _ level:Int, _ playing:Bool = true, _ draining:Bool = false, _ active:Bool = true, _ repairable:Bool = true) -> (state:DirectState,repair:Bool) {
    monitor.update(now:Double(t),input:Float(level)/32768,output:level,scale:32768,
                   ready:playing,recovering:draining,running:active,canRepair:repairable)
}
for t in 0..<4 { precondition(signal(t,16384).state == .receiving(-6)) }
precondition(signal(4,0,false).state == .buffering)
precondition(signal(5,16384,true,true).state == .recovering)
for t in 6..<10 { precondition(signal(t,16384).state.hasAudio) }
for t in 10..<20 { precondition(signal(t,0,true,false,false).state == .waiting) }
for t in 20..<26 { precondition(!signal(t,0).repair) }
precondition(signal(26,0).repair)
for t in 27..<50 {
    let sample = signal(t,0)
    precondition(sample.state == .noSignal && !sample.repair && !sample.state.hasAudio)
}
precondition(signal(50,8192).state == .receiving(-12))
monitor = SignalMonitor()
for t in 0..<10 { precondition(!signal(t,0).repair) }
precondition(signal(10,0).state == .noSignal)
for t in 11..<20 { precondition(signal(t,16384).state.hasAudio) }
for t in 20..<40 { precondition(!signal(t,0,true,false,true,false).repair) }
print("PASS: capture states, paused source, one recovery, manual fallback, multi-route safety")
