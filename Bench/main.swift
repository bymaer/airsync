import Foundation
import AVFoundation
import Darwin
setbuf(stdout,nil)
func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue:info)/4)
    let r = withUnsafeMutablePointer(to:&info) {
        $0.withMemoryRebound(to:integer_t.self,capacity:Int(count)) {
            task_info(mach_task_self_,task_flavor_t(TASK_VM_INFO),$0,&count)
        }
    }
    precondition(r == KERN_SUCCESS)
    return Int(info.phys_footprint)/1024
}
func liveKiB() -> UInt64 {
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil,&stats)
    return UInt64(stats.size_in_use)/1024
}
func spin(_ seconds:Double) { RunLoop.main.run(until:Date(timeIntervalSinceNow:seconds)) }
func measure(_ label:String,_ work:()->Void) {
    let c=clock(), t=ProcessInfo.processInfo.systemUptime
    work()
    let wall=ProcessInfo.processInfo.systemUptime-t
    print(label,"CPU seconds",Double(clock()-c)/Double(CLOCKS_PER_SEC),"wall",wall,"footprint KiB",footprint())
}
weak var releasedMix: DirectMix?
weak var releasedItem: AVPlayerItem?
weak var releasedRenderer: Renderer?
weak var releasedPlayer: DirectPlayer?
func cycle(_ blocks:Int) {
    let p=DirectPlayer()
    releasedPlayer=p
    p.player.isMuted=true
    p.prepare(48000)
    spin(0.45)
    let renderer=Renderer(sampleRate:48000,probe:false,others:false)
    releasedRenderer=renderer
    let m=DirectMix(rate:48000,local:true,second:false)
    releasedMix=m
    renderer.directMix=m
    p.mix=m
    releasedItem=p.player.currentItem
    for _ in 0..<blocks {
        for _ in 0..<960 { _ = m.send(0.25,-0.25,0,0) }
        spin(0.02)
    }
    if blocks>100 { precondition(p.playing && p.outputPeak>0); print("stream KiB",footprint()) }
    p.stop()
    spin(0.2)
}
func checkRelease() {
    spin(0.2)
    print("released mix/renderer/player/item",releasedMix == nil,releasedRenderer == nil,releasedPlayer == nil,releasedItem == nil)
    precondition(releasedMix == nil && releasedRenderer == nil && releasedPlayer == nil)
}
autoreleasepool { cycle(25) }
checkRelease()
measure("idle") { spin(2) }
measure("muted player + synthetic audio") { autoreleasepool { cycle(350) } }
checkRelease()
let cycles = Int(ProcessInfo.processInfo.environment["CYCLES"] ?? "") ?? 12
for i in 1...max(1,cycles) {
    autoreleasepool { cycle(10) }
    checkRelease()
    print("after stop",i,footprint(),"live heap KiB",liveKiB())
}
measure("idle after stop") { spin(2) }
