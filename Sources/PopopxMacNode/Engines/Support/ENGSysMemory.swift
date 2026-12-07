//
//  ENGSysMemory.swift
//  PopopxMacNode — shared engine support, extracted from
//  TenBusinessEngines.swift (P1-01). Behaviour is unchanged.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

// MARK: - Memory probe

/// Free/total unified memory without spawning a process. `vm_stat` numbers come
/// straight from the kernel, and `Sysctl.memorySize` gives the same physical
/// total the hardware probe reports.
public enum ENGSysMemory {
    public static var totalBytes: Int64 { Int64(Sysctl.memorySize) }
    public static var totalGB: Int { max(1, Int((Double(totalBytes) / 1_073_741_824).rounded())) }

    /// Pages the compressor is happy to hand back: free + inactive +
    /// speculative. Purgeable is excluded on purpose — a render must not rely on
    /// memory some other process still considers live.
    public static func freeBytes() -> Int64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &stats) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let pageSize = Int64(vm_kernel_page_size)
        let pages = Int64(stats.free_count) + Int64(stats.inactive_count) + Int64(stats.speculative_count)
        return max(0, pages * pageSize)
    }

    public static func freeGB() -> Int { max(0, Int(Double(freeBytes()) / 1_073_741_824)) }

    /// Free memory minus what already-accepted jobs have reserved.
    public static func projectedFreeGB(reservedGB: Int) -> Int { max(0, freeGB() - reservedGB) }
}
