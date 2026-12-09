import CoreImage
import CoreVideo
import Darwin
import Foundation

@main
enum FlowBenchmark {
    private enum Mode: String {
        case vision, nvidia, optimized
    }

    private struct FrameTiming: Encodable {
        let frame: String
        let wallMilliseconds: Double
        let cpuMilliseconds: Double
        let corrected: Bool
    }

    private struct Run: Encodable {
        let mode: String
        let iteration: Int
        let frames: [FrameTiming]
    }

    private static func cpuTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4, let mode = Mode(rawValue: args[3]) else {
            FileHandle.standardError.write(Data("Usage: benchmark-flows PNG_DIRECTORY APP_RESOURCES vision|nvidia|optimized\n".utf8))
            exit(EXIT_FAILURE)
        }
        let input = URL(fileURLWithPath: args[1], isDirectory: true)
        let resources = URL(fileURLWithPath: args[2], isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: input, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "png" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { throw MediaError("The input directory contains no PNG frames.") }
        if mode != .vision && !NativeGazeFrontend.isAvailable(in: resources) {
            throw MediaError("This benchmark mode requires all NVIDIA frontend assets.")
        }

        let pool = try makePixelPool(width: FramePipeline.width, height: FramePipeline.height)
        let context = CIContext(options: [.cacheIntermediates: false])
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let bounds = CGRect(x: 0, y: 0, width: FramePipeline.width, height: FramePipeline.height)
        let sourceFrames = try files.map { file in
            guard let image = CIImage(contentsOf: file), image.extent == bounds else {
                throw MediaError("Expected a 1280 × 720 PNG at \(file.lastPathComponent).")
            }
            guard let buffer = makePixelBuffer(pool, limit: files.count) else {
                throw MediaError("Cannot allocate the input buffer.")
            }
            context.render(image, to: buffer, bounds: bounds, colorSpace: space)
            return buffer
        }
        let pipeline = try FramePipeline(resources: resources)
        let options = CorrectionOptions()
        func process(_ source: CVPixelBuffer) throws -> Bool {
            let result: (CVPixelBuffer, Bool)?
            switch mode {
            case .vision:
                result = try pipeline.process(source, region: EyeRegion.detect(source), options: options)
            case .nvidia:
                result = try pipeline.processNative(source)
            case .optimized:
                result = try pipeline.processOptimized(source, options: options)
            }
            guard let (_, corrected) = result else { throw MediaError("Unable to process the frame.") }
            return corrected
        }

        for source in sourceFrames.prefix(16) { _ = try process(source) }
        let encoder = JSONEncoder()
        for iteration in 1...3 {
            pipeline.resetTracking()
            let timings = try zip(files, sourceFrames).map { file, source in
                let startCPU = cpuTime()
                let start = ProcessInfo.processInfo.systemUptime
                let corrected = try process(source)
                return FrameTiming(frame: file.lastPathComponent,
                                   wallMilliseconds: (ProcessInfo.processInfo.systemUptime - start) * 1000,
                                   cpuMilliseconds: (cpuTime() - startCPU) * 1000,
                                   corrected: corrected)
            }
            let data = try encoder.encode(Run(mode: mode.rawValue, iteration: iteration, frames: timings))
            print(String(decoding: data, as: UTF8.self))
        }
    }
}
