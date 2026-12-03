import CoreML
import Foundation
let env = ProcessInfo.processInfo.environment
let H = Int(env["ANE_H"] ?? "") ?? 1117, W = Int(env["ANE_W"] ?? "") ?? 1728
func bench(_ path: String, _ units: MLComputeUnits, _ name: String) {
  do {
    let compiled = try MLModel.compileModel(at: URL(fileURLWithPath: path))
    let cfg = MLModelConfiguration(); cfg.computeUnits = units
    let t0 = Date()
    let m = try MLModel(contentsOf: compiled, configuration: cfg)
    let load = Date().timeIntervalSince(t0) * 1000
    let a = try MLMultiArray(shape: [3, NSNumber(value: H), NSNumber(value: W)], dataType: .float32)
    let p = a.dataPointer.bindMemory(to: Float.self, capacity: 3 * H * W)
    for i in 0..<(3 * H * W) { p[i] = Float(i % 255) / 255 }
    let input = try MLDictionaryFeatureProvider(dictionary: ["image": a])
    for _ in 0..<3 { _ = try m.prediction(from: input) }
    var ts: [Double] = []
    for _ in 0..<20 { let s = Date(); _ = try m.prediction(from: input); ts.append(Date().timeIntervalSince(s) * 1000) }
    ts.sort()
    print(String(format: "%@ %-14@ load %6.0f ms, predict median %6.2f ms, best %6.2f", (path as NSString).lastPathComponent, name, load, ts[10], ts[0]))
  } catch { print(path, name, "ERROR", error) }
}
for path in CommandLine.arguments.dropFirst() {
  bench(path, .cpuOnly, "cpu")
  bench(path, .cpuAndGPU, "cpu+gpu")
  bench(path, .cpuAndNeuralEngine, "cpu+ane")
}
