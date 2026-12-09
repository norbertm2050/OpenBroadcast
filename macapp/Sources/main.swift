import AppKit
import Foundation

if CommandLine.arguments.dropFirst().first == "--check-virtual-camera" {
    do {
        print(try SelfTest.checkVirtualCamera())
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

if CommandLine.arguments.dropFirst().first == "--optimized-sequence" {
    do {
        try SelfTest.optimizedSequence(arguments: CommandLine.arguments, resources: Bundle.main.resourceURL!)
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

if CommandLine.arguments.dropFirst().first == "--native-sequence" {
    do {
        try SelfTest.nativeSequence(arguments: CommandLine.arguments, resources: Bundle.main.resourceURL!)
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

if CommandLine.arguments.dropFirst().first == "--motion-test" {
    do {
        try SelfTest.motion(arguments: CommandLine.arguments, resources: Bundle.main.resourceURL!)
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

if CommandLine.arguments.dropFirst().first == "--self-test" {
    do {
        try SelfTest.run(arguments: CommandLine.arguments, resources: Bundle.main.resourceURL!)
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

if CommandLine.arguments.dropFirst().first == "--list-cameras" {
    for device in CaptureController.cameras() {
        print("Input: \(device.localizedName)")
    }
    for endpoint in CameraEndpoint.allCases where CMIODevice.find(endpoint) != nil {
        print("Output: \(endpoint.rawValue)")
    }
    exit(EXIT_SUCCESS)
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let delegate = MenuApp()
application.delegate = delegate
application.run()
