// SPDX-License-Identifier: BSD-2-Clause-Patent
// Development Mac only. Exercise the same arm64 Image and ext4 disk on PCI
// virtio devices. This cannot validate elden's RM, MMIO or memory ownership.
import Foundation
import Virtualization

final class Monitor: NSObject, VZVirtualMachineDelegate {
    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        print("MAC_TEST_GUEST_STOPPED")
        exit(0)
    }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        print("Mac test guest failed \(error)")
        exit(1)
    }
}

let args = CommandLine.arguments
guard args.count == 4, ["first", "docker", "ssh"].contains(args[1]), VZVirtualMachine.isSupported else {
    print("Requires an Apple silicon development Mac. Usage: mac-smoke first|docker|ssh Image disk.img")
    exit(2)
}
let first = args[1] == "first"
let online = args[1] == "ssh"
let kernel = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: args[2]))
let rw = first ? "ro" : "rw"
let epoch = Int64(Date().timeIntervalSince1970)
kernel.commandLine = "console=hvc0 root=/dev/vda rootwait \(rw) elden.epoch=\(epoch) elden.test=\(args[1])"
let config = VZVirtualMachineConfiguration()
config.bootLoader = kernel
config.cpuCount = first ? 1 : 4
config.memorySize = first ? 512 << 20 : 2048 << 20
let console = VZVirtioConsoleDeviceSerialPortConfiguration()
console.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: .standardOutput)
config.serialPorts = [console]
let disk = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: args[3]), readOnly: first)
config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]
config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
if online {
    let nic = VZVirtioNetworkDeviceConfiguration()
    nic.attachment = VZNATNetworkDeviceAttachment()
    config.networkDevices = [nic]
}
try config.validate()
let machine = VZVirtualMachine(configuration: config)
let monitor = Monitor()
machine.delegate = monitor
machine.start { result in
    if case .failure(let error) = result {
        print("Mac test launch failed \(error)")
        exit(1)
    }
}
dispatchMain()
