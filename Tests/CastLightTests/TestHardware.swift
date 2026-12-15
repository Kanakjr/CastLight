import Darwin

/// Where the tests run. GitHub's macOS runners are virtual machines: no VideoToolbox ML processors, no hardware
/// ProRes decoder, and a slower paravirtual GPU. The few tests that need those are skipped there, with the reason
/// shown in the results; they still run on a Mac.
enum TestHardware {
    static let isVirtualMachine: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value == 1
    }()
}
