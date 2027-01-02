import Darwin
import Foundation

struct ExternalProcessResult {
    let terminationStatus: Int32
    let output: String
    let outputWasTruncated: Bool
}

enum ExternalProcessError: LocalizedError {
    case launchFailed(String)
    case cancelled
    case timedOut(String, TimeInterval, String)

    var errorDescription: String? {
        switch self {
        case .launchFailed(let message):
            return message
        case .cancelled:
            return "Process cancelled."
        case .timedOut(let executable, let timeout, let output):
            let details = output.isEmpty ? "" : "\n\(output)"
            return "\(URL(fileURLWithPath: executable).lastPathComponent) timed out after \(Int(timeout)) seconds.\(details)"
        }
    }
}

enum ExternalProcessRunner {
    private static let maximumInputBytes = 64 * 1024 * 1024

    static func run(
        executable: String,
        arguments: [String],
        control: DownloadJobControl? = nil,
        timeout: TimeInterval,
        inputData: Data? = nil,
        outputLimitBytes: Int = 512 * 1024,
        standardErrorToNull: Bool = false,
        environmentOverrides: [String: String] = [:],
        currentDirectoryURL: URL? = nil,
        onOutput: ((String) -> Void)? = nil
    ) throws -> ExternalProcessResult {
        guard timeout.isFinite, timeout > 0, outputLimitBytes > 0 else {
            throw launchError("The process timeout must be greater than zero.")
        }
        var descriptors: [Int32] = [0, 0]
        guard descriptors.withUnsafeMutableBufferPointer({ pipe($0.baseAddress) }) == 0 else {
            throw launchError("Could not create a process output pipe.")
        }
        for descriptor in descriptors {
            let descriptorFlags = fcntl(descriptor, F_GETFD)
            guard descriptorFlags >= 0,
                  fcntl(descriptor, F_SETFD, descriptorFlags | FD_CLOEXEC) == 0
            else {
                close(descriptors[0])
                close(descriptors[1])
                throw launchError("Could not secure process output handles.")
            }
        }
        defer {
            close(descriptors[0])
            close(descriptors[1])
        }

        var inputDescriptor: Int32?
        var inputFileURL: URL?
        defer {
            if let inputDescriptor { close(inputDescriptor) }
            if let inputFileURL { try? FileManager.default.removeItem(at: inputFileURL) }
        }
        if let inputData {
            guard inputData.count <= Self.maximumInputBytes else {
                throw launchError("The process input exceeds the 64 MB limit.")
            }
            let inputFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("podly-process-\(UUID().uuidString).json")
            do {
                try inputData.write(to: inputFile, options: .atomic)
            } catch {
                throw launchError("Could not create process input: \(error.localizedDescription)")
            }
            inputFileURL = inputFile
            let descriptor = inputFile.path.withCString { open($0, O_RDONLY) }
            guard descriptor >= 0 else {
                throw launchError("Could not open process input: \(String(cString: strerror(errno)))")
            }
            inputDescriptor = descriptor
            let descriptorFlags = fcntl(descriptor, F_GETFD)
            guard descriptorFlags >= 0,
                  fcntl(descriptor, F_SETFD, descriptorFlags | FD_CLOEXEC) == 0
            else {
                throw launchError("Could not secure the process input handle.")
            }
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw launchError("Could not initialize process file actions.")
        }
        defer {
            posix_spawn_file_actions_destroy(&actions)
        }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw launchError("Could not initialize process attributes.")
        }
        defer {
            posix_spawnattr_destroy(&attributes)
        }

        let spawnFlags = Int16(POSIX_SPAWN_SETPGROUP)
        let directoryResult = currentDirectoryURL.map {
            posix_spawn_file_actions_addchdir_np(&actions, $0.path)
        } ?? 0
        let stdinDupResult: Int32
        let stdinCloseResult: Int32
        if let inputDescriptor {
            stdinDupResult = posix_spawn_file_actions_adddup2(
                &actions,
                inputDescriptor,
                STDIN_FILENO
            )
            stdinCloseResult = posix_spawn_file_actions_addclose(&actions, inputDescriptor)
        } else {
            stdinDupResult = 0
            stdinCloseResult = 0
        }
        let stderrResult: Int32
        if standardErrorToNull {
            stderrResult = posix_spawn_file_actions_addopen(
                &actions,
                STDERR_FILENO,
                "/dev/null",
                O_WRONLY,
                0
            )
        } else {
            stderrResult = posix_spawn_file_actions_adddup2(
                &actions,
                descriptors[1],
                STDERR_FILENO
            )
        }
        guard posix_spawnattr_setflags(&attributes, spawnFlags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              stdinDupResult == 0,
              posix_spawn_file_actions_adddup2(&actions, descriptors[1], STDOUT_FILENO) == 0,
              stderrResult == 0,
              posix_spawn_file_actions_addclose(&actions, descriptors[0]) == 0,
              posix_spawn_file_actions_addclose(&actions, descriptors[1]) == 0,
              stdinCloseResult == 0,
              directoryResult == 0
        else {
            throw launchError("Could not configure process output or process group.")
        }

        let values = [executable] + arguments
        guard !values.contains(where: { $0.contains("\0") }) else {
            throw launchError("A process argument contains an invalid null character.")
        }
        var argv = values.map { strdup($0) }
        guard argv.allSatisfy({ $0 != nil }) else {
            argv.compactMap { $0 }.forEach { free($0) }
            throw launchError("Could not prepare process arguments.")
        }
        argv.append(nil)
        defer { argv.compactMap { $0 }.forEach { free($0) } }

        var environment = ProcessInfo.processInfo.environment
        environmentOverrides.forEach { environment[$0.key] = $0.value }
        let environmentValues = environment.map { "\($0.key)=\($0.value)" }
        guard !environmentValues.contains(where: { $0.contains("\0") }) else {
            throw launchError("A process environment value contains an invalid null character.")
        }
        var envp = environmentValues.map { strdup($0) }
        guard envp.allSatisfy({ $0 != nil }) else {
            envp.compactMap { $0 }.forEach { free($0) }
            throw launchError("Could not prepare process environment.")
        }
        envp.append(nil)
        defer { envp.compactMap { $0 }.forEach { free($0) } }

        var processID: pid_t = 0
        let spawnResult = argv.withUnsafeMutableBufferPointer { arguments in
            envp.withUnsafeMutableBufferPointer { environment in
                executable.withCString {
                    posix_spawn(
                        &processID,
                        $0,
                        &actions,
                        &attributes,
                        arguments.baseAddress,
                        environment.baseAddress
                    )
                }
            }
        }
        guard spawnResult == 0 else {
            throw launchError(String(cString: strerror(spawnResult)))
        }

        close(descriptors[1])
        descriptors[1] = -1
        if let descriptor = inputDescriptor {
            close(descriptor)
            inputDescriptor = nil
        }
        control?.attach(processGroupID: processID)
        defer { control?.detach(processGroupID: processID) }

        let flags = fcntl(descriptors[0], F_GETFL)
        guard flags >= 0,
              fcntl(descriptors[0], F_SETFL, flags | O_NONBLOCK) == 0
        else {
            terminateGroup(processID, processExited: false)
            throw launchError("Could not configure process output reading.")
        }

        var output = BoundedOutput(maximumBytes: outputLimitBytes)
        var processExited = false
        var pipeClosed = false
        var waitStatus: Int32 = 0
        var deadline = Date().addingTimeInterval(timeout)
        var previousCheck = Date()

        while !processExited || !pipeClosed {
            if control?.isCancelled == true {
                terminateGroup(processID, processExited: processExited)
                throw ExternalProcessError.cancelled
            }
            let now = Date()
            if control?.isPaused == true {
                deadline = deadline.addingTimeInterval(now.timeIntervalSince(previousCheck))
            }
            previousCheck = now
            if now >= deadline {
                terminateGroup(processID, processExited: processExited)
                throw ExternalProcessError.timedOut(executable, timeout, output.string)
            }

            var descriptor = pollfd(
                fd: descriptors[0],
                events: Int16(POLLIN | POLLHUP | POLLERR),
                revents: 0
            )
            let pollResult = poll(&descriptor, 1, 100)
            if pollResult < 0, errno != EINTR {
                terminateGroup(processID, processExited: processExited)
                throw launchError("Could not read process output: \(String(cString: strerror(errno)))")
            }

            if pollResult > 0, descriptor.revents != 0 {
                var chunk = [UInt8](repeating: 0, count: 16 * 1024)
                while true {
                    let count = read(descriptors[0], &chunk, chunk.count)
                    if count > 0 {
                        let data = Data(chunk.prefix(count))
                        output.append(data)
                        onOutput?(String(decoding: data, as: UTF8.self))
                    } else if count == 0 {
                        pipeClosed = true
                        break
                    } else if errno == EAGAIN || errno == EWOULDBLOCK {
                        break
                    } else if errno != EINTR {
                        pipeClosed = true
                        break
                    }
                }
            }

            if !processExited {
                let result = waitpid(processID, &waitStatus, WNOHANG)
                if result == processID {
                    processExited = true
                } else if result < 0, errno != EINTR {
                    terminateGroup(processID, processExited: false)
                    throw launchError("Could not wait for the process: \(String(cString: strerror(errno)))")
                }
            }
        }

        if control?.isCancelled == true {
            throw ExternalProcessError.cancelled
        }
        let terminationStatus: Int32
        if waitStatus & 0x7f == 0 {
            terminationStatus = (waitStatus >> 8) & 0xff
        } else if waitStatus & 0x7f != 0x7f {
            terminationStatus = 128 + (waitStatus & 0x7f)
        } else {
            terminationStatus = -1
        }
        return ExternalProcessResult(
            terminationStatus: terminationStatus,
            output: output.string,
            outputWasTruncated: output.wasTruncated
        )
    }

    private static func terminateGroup(_ processID: pid_t, processExited: Bool) {
        _ = kill(-processID, SIGCONT)
        _ = kill(-processID, SIGTERM)
        usleep(150_000)
        _ = kill(-processID, SIGKILL)
        guard !processExited else { return }
        var status: Int32 = 0
        while waitpid(processID, &status, 0) < 0, errno == EINTR {}
    }

    private static func launchError(_ message: String) -> ExternalProcessError {
        .launchFailed(message)
    }

    private struct BoundedOutput {
        private let maximumBytes: Int
        private var chunks: [Data] = []
        private var byteCount = 0
        private(set) var wasTruncated = false

        init(maximumBytes: Int) {
            self.maximumBytes = maximumBytes
        }

        mutating func append(_ data: Data) {
            chunks.append(data)
            byteCount += data.count
            while byteCount > maximumBytes, !chunks.isEmpty {
                let excess = byteCount - maximumBytes
                if chunks[0].count <= excess {
                    byteCount -= chunks.removeFirst().count
                } else {
                    chunks[0].removeFirst(excess)
                    byteCount -= excess
                }
                wasTruncated = true
            }
        }

        var string: String {
            let prefix = wasTruncated ? "[Earlier output omitted. Showing the latest output.]\n" : ""
            return prefix + String(decoding: chunks.reduce(into: Data()) { $0.append($1) }, as: UTF8.self)
        }
    }
}

enum ExecutableLocator {
    private static let lock = NSLock()
    private static var cache: [String: String] = [:]

    static func find(named name: String, candidates: [String] = []) -> String? {
        lock.lock()
        if let cached = cache[name],
           FileManager.default.isExecutableFile(atPath: cached) {
            lock.unlock()
            return cached
        }
        cache.removeValue(forKey: name)
        lock.unlock()

        let pathCandidates = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent(name).path }
        let resolvedPath: String
        if let path = (candidates + pathCandidates).first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) {
            resolvedPath = path
        } else {
            guard name.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
                  let result = try? ExternalProcessRunner.run(
                    executable: "/bin/zsh",
                    arguments: ["-lc", "command -v \(name)"],
                    timeout: 5
                  ),
                  result.terminationStatus == 0,
                  let shellPath = result.output
                    .split(whereSeparator: \.isNewline)
                    .reversed()
                    .map(String.init)
                    .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            else { return nil }
            resolvedPath = shellPath
        }

        lock.lock()
        cache[name] = resolvedPath
        lock.unlock()
        return resolvedPath
    }
}

enum DownloadHTTPClient {
    enum ClientError: LocalizedError {
        case invalidResponse
        case unsuccessfulStatus(Int)
        case responseTooLarge(Int)

        var errorDescription: String? {
            switch self {
            case .invalidResponse:
                return "The server returned an invalid response."
            case .unsuccessfulStatus(let status):
                return "The server returned HTTP \(status)."
            case .responseTooLarge(let limit):
                return "The response exceeds the \(limit / (1024 * 1024)) MB download limit."
            }
        }
    }

    static func data(
        for request: URLRequest,
        maximumBytes: Int,
        control: DownloadJobControl? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        guard request.url?.scheme?.lowercased() == "https" else {
            throw ClientError.invalidResponse
        }
        let requestTask = Task {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw ClientError.invalidResponse
            }
            guard httpResponse.statusCode == 200,
                  httpResponse.url?.scheme?.lowercased() == "https"
            else {
                throw ClientError.unsuccessfulStatus(httpResponse.statusCode)
            }
            if httpResponse.expectedContentLength > maximumBytes {
                throw ClientError.responseTooLarge(maximumBytes)
            }

            var data = Data()
            if httpResponse.expectedContentLength > 0 {
                data.reserveCapacity(Int(httpResponse.expectedContentLength))
            }
            for try await byte in bytes {
                guard data.count < maximumBytes else {
                    throw ClientError.responseTooLarge(maximumBytes)
                }
                data.append(byte)
            }
            return (data, httpResponse)
        }
        let cancellationID = control?.addCancellationHandler {
            requestTask.cancel()
        }
        defer {
            if let cancellationID {
                control?.removeCancellationHandler(cancellationID)
            }
        }
        return try await withTaskCancellationHandler {
            try await requestTask.value
        } onCancel: {
            requestTask.cancel()
        }
    }
}

extension ExecutableLocator {
    static func spotDL() -> String? {
        find(
            named: "spotdl",
            candidates: [
                "/opt/homebrew/bin/spotdl",
                "/usr/local/bin/spotdl",
                "\(NSHomeDirectory())/.local/bin/spotdl",
                "\(NSHomeDirectory())/Library/Python/3.12/bin/spotdl",
                "\(NSHomeDirectory())/Library/Python/3.13/bin/spotdl",
                "\(NSHomeDirectory())/Library/Python/3.14/bin/spotdl"
            ]
        )
    }

    static func backupTool(_ name: String) -> String? {
        find(
            named: name,
            candidates: [
                "/opt/homebrew/bin/\(name)",
                "/usr/local/bin/\(name)",
                "\(NSHomeDirectory())/.local/bin/\(name)"
            ]
        )
    }
}
