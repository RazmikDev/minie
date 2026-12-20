import Foundation
import MinieCore

/// Connects only to Ollama on this Mac. Inspect the selected tag before sending any prompt.
public struct OllamaModelClient: ModelClient {
    public let name: String
    private static let endpoint = URL(string: "http://127.0.0.1:11434/api/")!
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 300
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    public init(name: String) { self.name = name }

    public func availability() async -> CapabilityState {
        do {
            _ = try await localWindow()
            return .available
        } catch {
            return .unavailable(reason: String(describing: Self.failure(error)))
        }
    }

    public func contextSize() async -> Int {
        (try? await localWindow()) ?? TaskContext.fallbackContextSize
    }

    public func tokenCount(_ text: String) async throws -> Int {
        (text.utf8.count + 3) / 4
    }

    private func post(_ path: String, _ body: JSONValue) throws -> URLRequest {
        var request = URLRequest(url: Self.endpoint.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func localWindow() async throws -> Int {
        let (data, response) = try await Self.session.data(for: post("show", ["model": .string(name)]))
        try check(response, data: data)
        return try Self.localWindow(for: name, metadata: data)
    }

    static func localWindow(for name: String, metadata data: Data) throws -> Int {
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        guard metadata.remote_model == nil, metadata.remote_host == nil,
              case .string(let architecture) = metadata.model_info?["general.architecture"] else {
            throw TaskFailure(.modelUnavailable, "Ollama must have local weights for \(name).")
        }
        if let capabilities = metadata.capabilities, !capabilities.contains("completion") {
            throw TaskFailure(.modelUnavailable, "\(name) does not support chat.")
        }
        // Bound memory use when running large models. Request this same window in /api/chat.
        let maximum: Int
        if case .number(let size) = metadata.model_info?[architecture + ".context_length"],
           let length = Int(exactly: size), length > 0 { maximum = length }
        else { maximum = TaskContext.fallbackContextSize }
        let configured = metadata.serving_context_length ?? 0
        return min(maximum, configured > 0 ? configured : 8192, 8192)
    }

    private func check(_ response: URLResponse, data: Data) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status != 200 else { return }
        if status == 404 {
            throw TaskFailure(.modelUnavailable, "Ollama could not find \(name). Check the tag with 'ollama list'.")
        }
        let detail = (try? JSONDecoder().decode(ServerError.self, from: data))?.error
        throw TaskFailure(status == 503 ? .modelBusy : .modelUnavailable, "Ollama (\(status)): \(detail ?? HTTPURLResponse.localizedString(forStatusCode: status))")
    }

    public func streamText(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    _ = try await chat(request, format: nil) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.failure(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func generateStructured(_ request: ModelRequest, schema: StructuredSchema) async throws -> JSONValue {
        do {
            let content = try await chat(request, format: schema.ollamaSchema) { _ in }
            return try JSONDecoder().decode(JSONValue.self, from: Data(content.utf8))
        } catch {
            throw Self.failure(error)
        }
    }

    private func chat(_ request: ModelRequest, format: JSONValue?, emit: (ModelStreamEvent) -> Void) async throws -> String {
        var options: [String: JSONValue] = ["num_ctx": .number(Double(try await localWindow()))]
        if let temperature = request.temperature { options["temperature"] = .number(temperature) }
        if let limit = request.maximumResponseTokens { options["num_predict"] = .number(Double(limit)) }
        var instructions = request.instructions
        if let format {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let json = String(decoding: try encoder.encode(format), as: UTF8.self)
            instructions += "\nRespond with a JSON value matching this schema:\n" + json
        }
        var body: [String: JSONValue] = [
            "model": .string(name), "stream": true, "options": .object(options),
            "messages": [["role": "system", "content": .string(instructions)], ["role": "user", "content": .string(request.prompt)]],
        ]
        body["format"] = format
        let (bytes, response) = try await Self.session.bytes(for: post("chat", .object(body)))
        if (response as? HTTPURLResponse)?.statusCode != 200 {
            var data = Data()
            for try await byte in bytes.prefix(8192) { data.append(byte) }
            try check(response, data: data)
        }

        var content = ""
        let decoder = JSONDecoder()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let chunk = try decoder.decode(Chunk.self, from: Data(line.utf8))
            if let error = chunk.error { throw TaskFailure(.modelUnavailable, "Ollama: " + error) }
            if let delta = chunk.message?.content, !delta.isEmpty {
                content += delta
                if format == nil { emit(.snapshot(content)) }
            }
            if chunk.done == true {
                if format != nil, chunk.done_reason == "length", (try? decoder.decode(JSONValue.self, from: Data(content.utf8))) == nil {
                    throw TaskFailure(.invalidStructuredOutput, "Ollama reached the output token limit before completing the JSON response.")
                }
                if let input = chunk.prompt_eval_count, let output = chunk.eval_count {
                    emit(.usage(inputTokens: input, outputTokens: output))
                }
                return content
            }
        }
        throw TaskFailure(.modelUnavailable, "Ollama closed the connection before finishing its reply.")
    }

    private static func failure(_ error: any Error) -> any Error {
        if Task.isCancelled || (error as? URLError)?.code == .cancelled { return CancellationError() }
        if error is DecodingError { return TaskFailure(.invalidStructuredOutput, "Ollama returned an invalid response.") }
        if let error = error as? URLError {
            return TaskFailure(error.code == .timedOut ? .timeout : .modelUnavailable,
                               "Could not reach local Ollama at 127.0.0.1:11434. \(error.localizedDescription)")
        }
        return error
    }

    private struct Metadata: Decodable {
        let remote_model, remote_host: String?
        let capabilities: [String]?
        let model_info: [String: JSONValue]?
        let serving_context_length: Int?
    }
    private struct ServerError: Decodable { let error: String }
    private struct Chunk: Decodable {
        struct Message: Decodable { let content: String }
        let message: Message?
        let done: Bool?
        let done_reason: String?
        let error: String?
        let prompt_eval_count, eval_count: Int?
    }
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
