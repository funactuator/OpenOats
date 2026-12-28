import Foundation

/// Removes the far side's echo from a microphone signal, 16 kHz mono, one hop at a time.
public protocol EchoCanceller: AnyObject {
    /// `mic` and `reference` are `LocalVQE.hop` samples; `out` receives the cleaned microphone, one hop late.
    func process(mic: UnsafePointer<Float>, reference: UnsafePointer<Float>, out: UnsafeMutablePointer<Float>) throws
}

/// LocalVQE, a neural echo canceller, loaded at run time from the library built by `scripts/build_localvqe.sh`.
/// It finds the delay between the two signals itself.
public final class LocalVQE: EchoCanceller {
    public static let hop = 256
    static let modelName = "localvqe-v1.3-4.8M-f32.gguf"

    public struct Files: Sendable {
        public var library: URL
        public var model: URL

        public init(directory: URL) {
            library = directory.appendingPathComponent("liblocalvqe.dylib")
            model = directory.appendingPathComponent(LocalVQE.modelName)
        }

        /// The app bundle's copy, or the folder in `OATS_LOCALVQE_DIR`. nil when the app was built without it.
        public static var installed: Files? {
            var files: Files?
            if let path = ProcessInfo.processInfo.environment["OATS_LOCALVQE_DIR"] {
                files = Files(directory: URL(fileURLWithPath: path))
            } else if let frameworks = Bundle.main.privateFrameworksURL, let resources = Bundle.main.resourceURL {
                var bundled = Files(directory: resources)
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
