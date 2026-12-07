// Tone map of <file> (2-ch float32): zero-crossing frequency per 0.05 s window (rate from the segments file),
// merged into runs; "sil" for peak < 1e-4. usage: tones file segments
import Foundation
let a = CommandLine.arguments; let d = FileManager.default.contents(atPath: a[1])!
let x: [Float] = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
let sg: [(Int, Double)] = (try! String(contentsOfFile: a[2], encoding: .utf8)).split(separator: "\n").compactMap { l in let f = l.split(separator: " "); return f.count == 2 ? (Int(f[0])!, Double(f[1])!) : nil }
func rateAt(_ i: Int) -> Double { var r = sg[0].1; for (s, b) in sg where s <= i { r = b }; return r }
let n = x.count / 2; var i = 0; var cur = ""; var start = 0
func flush(_ end: Int) { if !cur.isEmpty { print(String(format: "%9d..%9d %7.3f s @%6d  %@", start, end, Double(end - start) / rateAt(start), Int(rateAt(start)), cur)) } }
while i < n {
    let r = rateAt(i); let W = Int(r * 0.05); let e = min(n, i + W); var pk: Float = 0; var zc = 0
    for k in i..<e { pk = max(pk, abs(x[2*k])); if k > i && (x[2*k] < 0) != (x[2*(k-1)] < 0) { zc += 1 } }
    let lab = pk < 1e-4 ? "sil" : String(Int((Double(zc) / 2 / (Double(e - i) / r) / 25).rounded() * 25)) + " Hz"
    if lab != cur { flush(i); cur = lab; start = i }
    i = e
}
flush(n)
