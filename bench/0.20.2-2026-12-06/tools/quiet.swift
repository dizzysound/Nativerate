// Windows of W frames whose peak is under T in <file> (2-ch float32) between frames a and b; merges runs.
// usage: quiet file a b [W=64] [T=1e-4]
import Foundation
let a = CommandLine.arguments; let d = FileManager.default.contents(atPath: a[1])!
let x: [Float] = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
let s = Int(a[2])!, e = min(Int(a[3])!, x.count / 2), W = a.count > 4 ? Int(a[4])! : 64, T = a.count > 5 ? Float(a[5])! : 1e-4
var runStart = -1, i = s
while i + W <= e {
    var pk: Float = 0; for k in i..<(i + W) { pk = max(pk, abs(x[2*k]), abs(x[2*k+1])) }
    if pk < T { if runStart < 0 { runStart = i } } else if runStart >= 0 { print("quiet \(runStart)..\(i) (\(i - runStart) frames)"); runStart = -1 }
    i += W
}
if runStart >= 0 { print("quiet \(runStart)..\(e) to end") }
