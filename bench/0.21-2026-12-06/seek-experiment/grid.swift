// usage: grid file.f32 segments.txt [win_s]  -> per window: start s, rate, nonzero samples, % on 24-bit grid, % on 16-bit grid
import Foundation
let a = CommandLine.arguments; let d = FileManager.default.contents(atPath: a[1])!
let win = a.count > 3 ? Double(a[3])! : 0.25
var segs: [(Int, Double)] = []
for l in (try! String(contentsOfFile: a[2], encoding: .utf8)).split(separator: "\n") { let p = l.split(separator: " "); if p.count >= 2, let f = Int(p[0]), let r = Double(p[1]) { segs.append((f, r)) } }
let n = d.count / 8
d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
  let s = raw.bindMemory(to: Float.self)
  var t = 0.0
  for (i, seg) in segs.enumerated() {
    let end = i + 1 < segs.count ? segs[i+1].0 : n
    let w = Int(seg.1 * win); var f = seg.0
    while f + w <= end {
      var nz = 0, on24 = 0, on16 = 0
      for k in (f*2)..<((f+w)*2) { let x = Double(s[k]); if x == 0 { continue }; nz += 1
        let y24 = x * 8388608; if y24 == y24.rounded() { on24 += 1 }
        let y16 = x * 32768; if y16 == y16.rounded() { on16 += 1 } }
      if nz > 0 { print(String(format: "%8.2f %6.0f %7d %6.1f %6.1f", t, seg.1, nz, 100*Double(on24)/Double(nz), 100*Double(on16)/Double(nz))) }
      f += w; t += win
    }
  }
}
