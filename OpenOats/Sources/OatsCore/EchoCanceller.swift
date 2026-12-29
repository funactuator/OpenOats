import Foundation

/// The echo cleaners the user can choose from. The raw values are saved in Settings and passed to `oats clean`.
public enum EchoCleaner: String, Codable, Sendable, CaseIterable {
    case google
    case localVQE13 = "localvqe-1.3"
    case localVQE14 = "localvqe-1.4"

    public var name: String {
        switch self {
        case .google: "Google (WebRTC AEC3)"
        case .localVQE13: "LocalVQE 1.3 (default)"
        case .localVQE14: "LocalVQE 1.4 (small)"
        }
    }

    /// The cleaned copy it makes; one each, so changing the cleaner keeps the others.
    public var fileName: String {
        switch self {
        case .google: "mic-clean-google.m4a"
        case .localVQE13: "mic-clean-2.m4a"
        case .localVQE14: "mic-clean-localvqe-1.4.m4a"
        }
    }

    private var model: String { self == .localVQE14 ? "localvqe-v1.4-aec-200K-f32.gguf" : "localvqe-v1.3-4.8M-f32.gguf" }

    /// This build has what it needs.
    public var installed: Bool { self == .google ? WebRTCEchoCanceller.library != nil : LocalVQE.Files.installed(model: model) != nil }

    public func canceller() throws -> any EchoCanceller {
        if self == .google { return try WebRTCEchoCanceller() }
        guard let files = LocalVQE.Files.installed(model: model) else { throw LocalVQE.Failure() }
        return try LocalVQE(files: files)
    }
}

/// Removes the far side's echo from a microphone signal, mono at `rate`, one hop at a time.
public protocol EchoCanceller: AnyObject {
    var rate: Double { get }
    /// Samples in one call.
    var hop: Int { get }
    /// How many samples late the output is.
    var delay: Int { get }
    /// `mic` and `reference` are `hop` samples; `out` receives the cleaned microphone, `delay` samples late.
    func process(mic: UnsafePointer<Float>, reference: UnsafePointer<Float>, out: UnsafeMutablePointer<Float>) throws
}

extension EchoCanceller {
    public var rate: Double { TrackAudio.modelRate }
    public var hop: Int { LocalVQE.hop }
    public var delay: Int { hop }
}

/// LocalVQE, a neural echo canceller, loaded at run time from the library built by `scripts/build_localvqe.sh`.
/// It finds the delay between the two signals itself.
public final class LocalVQE: EchoCanceller {
    public static let hop = 256

    public struct Files: Sendable {
        public var library: URL
        public var model: URL

        public init(directory: URL, model name: String) {
            library = directory.appendingPathComponent("liblocalvqe.dylib")
            model = directory.appendingPathComponent(name)
        }

        /// The app bundle's copy, or the folder in `OATS_LOCALVQE_DIR`. nil when the app was built without it.
        static func installed(model: String) -> Files? {
            var files: Files?
            if let path = ProcessInfo.processInfo.environment["OATS_LOCALVQE_DIR"] {
                files = Files(directory: URL(fileURLWithPath: path), model: model)
            } else if let frameworks = Bundle.main.privateFrameworksURL, let resources = Bundle.main.resourceURL {
                var bundled = Files(directory: resources, model: model)
                bundled.library = frameworks.appendingPathComponent("liblocalvqe.dylib")
                files = bundled
            }
            guard let files, FileManager.default.fileExists(atPath: files.library.path),
                  FileManager.default.fileExists(atPath: files.model.path) else { return nil }
            return files
        }
    }

    public struct Failure: LocalizedError {
        public var errorDescription: String? { "The echo canceller couldn't run." }
    }

    private typealias NewOptions = @convention(c) () -> UInt
    private typealias SetString = @convention(c) (UInt, UnsafePointer<CChar>) -> Int32
    private typealias SetInt = @convention(c) (UInt, Int32) -> Int32
    private typealias NewContext = @convention(c) (UInt) -> UInt
    private typealias Free = @convention(c) (UInt) -> Void
    private typealias Frame = @convention(c) (UInt, UnsafePointer<Float>, UnsafePointer<Float>, Int32, UnsafeMutablePointer<Float>) -> Int32

    private let context: UInt
    private let free: Free
    private let frame: Frame

    public init(files: Files) throws {
        // Never closed: the library keeps global backend state.
        guard let library = dlopen(files.library.path, RTLD_NOW | RTLD_LOCAL) else { throw Failure() }
        func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
            guard let address = dlsym(library, name) else { throw Failure() }
            return unsafeBitCast(address, to: type)
        }
        let newOptions = try symbol("localvqe_options_new", NewOptions.self)
        let setModel = try symbol("localvqe_options_set_model_path", SetString.self)
        let setThreads = try symbol("localvqe_options_set_threads", SetInt.self)
        let newContext = try symbol("localvqe_new_with_options", NewContext.self)
        let freeOptions = try symbol("localvqe_options_free", Free.self)
        free = try symbol("localvqe_free", Free.self)
        frame = try symbol("localvqe_process_frame_f32", Frame.self)
        let options = newOptions()
        defer { freeOptions(options) }
        _ = files.model.path.withCString { setModel(options, $0) }
        _ = setThreads(options, 2) // it runs behind the user's work
        context = newContext(options)
        guard context != 0 else { throw Failure() }
    }

    deinit { free(context) }

    public func process(mic: UnsafePointer<Float>, reference: UnsafePointer<Float>, out: UnsafeMutablePointer<Float>) throws {
        guard frame(context, mic, reference, Int32(Self.hop), out) == 0 else { throw Failure() }
    }
}

/// WebRTC's AEC3, the echo canceller of Google Chrome and Meet, from the library `scripts/build_aec3.sh` builds.
/// Works at the Track rate, and finds the delay between the two signals itself, again and again.
public final class WebRTCEchoCanceller: EchoCanceller {
    public let rate = TrackAudio.sampleRate
    public let hop = 480
    /// Measured: the band splitting at 48 kHz.
    public let delay = 429

    /// The app bundle's copy; beside the LocalVQE folder where `OATS_LOCALVQE_DIR` names that one.
    static var library: URL? {
        let name = "liboats-aec3.dylib"
        let url = ProcessInfo.processInfo.environment["OATS_LOCALVQE_DIR"]
            .map { URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("webrtc-aec3/\(name)") }
            ?? Bundle.main.privateFrameworksURL?.appendingPathComponent(name)
        return url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    private typealias New = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias Free = @convention(c) (UnsafeMutableRawPointer) -> Void
    private typealias Frame = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<Float>, UnsafePointer<Float>, UnsafeMutablePointer<Float>) -> Int32
    private let context: UnsafeMutableRawPointer
    private let free: Free
    private let frame: Frame

    public init() throws {
        guard let url = Self.library, let library = dlopen(url.path, RTLD_NOW | RTLD_LOCAL),
              let new = dlsym(library, "oats_aec3_new"), let free = dlsym(library, "oats_aec3_free"),
              let frame = dlsym(library, "oats_aec3_process"),
              let context = unsafeBitCast(new, to: New.self)() else { throw LocalVQE.Failure() }
        self.context = context
        self.free = unsafeBitCast(free, to: Free.self)
        self.frame = unsafeBitCast(frame, to: Frame.self)
    }

    deinit { free(context) }

    public func process(mic: UnsafePointer<Float>, reference: UnsafePointer<Float>, out: UnsafeMutablePointer<Float>) throws {
        guard frame(context, mic, reference, out) == 0 else { throw LocalVQE.Failure() }
    }
}
