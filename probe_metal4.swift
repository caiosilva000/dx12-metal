// M0: Metal capability probe. No Xcode needed, only Command Line Tools.
// Build:  swiftc -O probe_metal4.swift -o probe_metal4
// Run:    ./probe_metal4
import Foundation
import Metal

func yn(_ b: Bool) -> String { b ? "yes" : "no" }

guard let device = MTLCreateSystemDefaultDevice() else {
    print("No Metal device found")
    exit(1)
}

print("== Device ==")
print("name:                    \(device.name)")
print("unified memory:          \(yn(device.hasUnifiedMemory))")
print("recommended working set: \(device.recommendedMaxWorkingSetSize / 1_048_576) MiB")
print("max buffer length:       \(device.maxBufferLength / 1_048_576) MiB")
print("max threadgroup memory:  \(device.maxThreadgroupMemoryLength) bytes")

print("\n== GPU families (raw values, so it builds on any SDK) ==")
let families: [(String, Int)] = [
    ("apple7 (M1)", 1007), ("apple8 (M2)", 1008), ("apple9 (M3/M4)", 1009),
    ("mac2", 2002), ("metal3", 5001), ("metal4", 5002),
]
for (name, raw) in families {
    if let fam = MTLGPUFamily(rawValue: raw) {
        print("\(name.padding(toLength: 16, withPad: " ", startingAt: 0)) \(yn(device.supportsFamily(fam)))")
    } else {
        print("\(name.padding(toLength: 16, withPad: " ", startingAt: 0)) (unknown to this SDK)")
    }
}

print("\n== Features ==")
print("argument buffers tier:   \(device.argumentBuffersSupport.rawValue)  (0 = tier1, 1 = tier2)")
print("raytracing:              \(yn(device.supportsRaytracing))")
print("function pointers:       \(yn(device.supportsFunctionPointers))")
print("dynamic libraries:       \(yn(device.supportsDynamicLibraries))")

print("\n== Metal 4 entry points (selector check, no SDK dependency) ==")
let obj = device as AnyObject
let selectors = [
    "newMTL4CommandQueue",
    "newCommandAllocator",
    "newArgumentTableWithDescriptor:error:",
    "newResidencySetWithDescriptor:error:",
    "newCompilerWithDescriptor:error:",
]
for s in selectors {
    print("\(s.padding(toLength: 40, withPad: " ", startingAt: 0)) \(yn(obj.responds(to: NSSelectorFromString(s))))")
}

print("\n== System ==")
let v = ProcessInfo.processInfo.operatingSystemVersion
print("macOS: \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")
