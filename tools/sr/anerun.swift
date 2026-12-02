// anerun model.mlmodel in.ppm out.ppm [cpu|gpu|ane]: run the refiner on one frame, report time
import CoreML
import Foundation
let a = CommandLine.arguments
func loadPPM(_ p: String) -> (Int, Int, [UInt8]) {
  let d = [UInt8](FileManager.default.contents(atPath: p)!)
  var i = 0, f: [Int] = []
  while f.count < 3 { while d[i] == 0x20 || d[i] == 0x0a { i += 1 }; if d[i] == 0x50 { i += 2; continue }
    var n = 0; while d[i] >= 0x30 && d[i] <= 0x39 { n = n * 10 + Int(d[i] - 0x30); i += 1 }; f.append(n) }
  return (f[0], f[1], Array(d[(i + 1)...]))
}
let (W, H, px) = loadPPM(a[2])
let cfg = MLModelConfiguration()
cfg.computeUnits = a.count > 4 && a[4] == "cpu" ? .cpuOnly : a.count > 4 && a[4] == "gpu" ? .cpuAndGPU : .cpuAndNeuralEngine
let m = try! MLModel(contentsOf: try! MLModel.compileModel(at: URL(fileURLWithPath: a[1])), configuration: cfg)
let arr = try! MLMultiArray(shape: [3, NSNumber(value: H), NSNumber(value: W)], dataType: .float32)
let p = arr.dataPointer.bindMemory(to: Float.self, capacity: 3 * H * W)
for y in 0..<H { for x in 0..<W { for c in 0..<3 { p[c * H * W + y * W + x] = Float(px[(y * W + x) * 3 + c]) / 255 } } }
let inp = try! MLDictionaryFeatureProvider(dictionary: ["image": arr])
_ = try! m.prediction(from: inp)
var best = 1e9
var out: MLFeatureProvider? = nil
for _ in 0..<5 { let t = Date(); out = try! m.prediction(from: inp); best = min(best, Date().timeIntervalSince(t) * 1000) }
let o = out!.featureValue(for: "out")!.multiArrayValue!
var buf = [UInt8](repeating: 0, count: W * H * 3)
let s = o.strides.map { $0.intValue }
for c in 0..<3 { for y in 0..<H { for x in 0..<W {
  let v = o[c * s[0] + y * s[1] + x * s[2]].floatValue
  buf[(y * W + x) * 3 + c] = UInt8(max(0, min(255, v * 255 + 0.5))) } } }
var hdr = Data("P6\n\(W) \(H)\n255\n".utf8); hdr.append(contentsOf: buf)
try! hdr.write(to: URL(fileURLWithPath: a[3]))
print(String(format: "%@: %.2f ms", a.count > 4 ? a[4] : "ane", best))
