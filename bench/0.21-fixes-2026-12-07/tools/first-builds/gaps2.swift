// Zero runs (both channels exactly 0) >= MIN frames in <prefix>.in.f32 / .out.f32 (2-ch float32), with the
// segment rate and the tone (zero-crossing estimate) of 4096 frames before and after each run.
// build: swiftc -O -o gaps2 gaps2.swift   usage: gaps2 prefix [min_frames]
import Foundation
let pre = CommandLine.arguments[1]; let MIN = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 64
func segs(_ p: String) -> [(Int, Double)] {
    (try! String(contentsOfFile: p, encoding: .utf8)).split(separator: "\n").compactMap { l in
        let f = l.split(separator: " "); return f.count == 2 ? (Int(f[0])!, Double(f[1])!) : nil }
}
func rateAt(_ sg: [(Int, Double)], _ i: Int) -> Double { var r = sg[0].1; for (a, b) in sg where a <= i { r = b }; return r }
for (ext, sname) in [("in", "in.segments.txt"), ("out", "segments.txt")] {
    let d = FileManager.default.contents(atPath: "\(pre).\(ext).f32")!
    let x: [Float] = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let n = x.count / 2; let sg = segs("\(pre).\(sname)")
    func tone(_ s: Int, _ e: Int, _ r: Double) -> Double {
        let a = max(0, s), b = min(n, e); if b - a < 256 { return 0 }
        var zc = 0; for i in (a + 1)..<b where (x[2*i] < 0) != (x[2*(i-1)] < 0) { zc += 1 }
        return Double(zc) / 2 / (Double(b - a) / r)
    }
    print("== \(ext): \(n) frames")
    var i = 0
    while i < n {
        if x[2*i] == 0 && x[2*i+1] == 0 {
            var j = i; while j < n && x[2*j] == 0 && x[2*j+1] == 0 { j += 1 }
            if j - i >= MIN && i > 0 && j < n {
                let r = rateAt(sg, i), r2 = rateAt(sg, j)
                print(String(format: "%@ at %9d len %7d (%7.1f ms @ %6d) before %7.1f Hz after %7.1f Hz", ext, i, j - i, Double(j - i) / r * 1000, Int(r), tone(i - 4096, i, r), tone(j, j + 4096, r2)))
            }
            i = j
        } else { i += 1 }
    }
}
