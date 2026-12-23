import Foundation

extension HearthJobsClient {
    public func read(manifests: [URL], locale: String) async throws -> Snapshot {
        var transportFailed = false
        for base in Self.jobBases(manifests) {
            do {
                if let snapshot = try await read(base: base, locale: locale) { return snapshot }
            } catch let failure as Failure where failure.requiresFence {
                throw failure
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                transportFailed = true
            }
        }
        if transportFailed { throw Failure.unavailable }
        throw Failure.legacy
    }

    public func resolve(_ request: TargetRequest, manifests: [URL], locale: String) async throws -> Resolution {
        let base = try await activeBase(manifests: manifests, locale: locale)
        let body = try JSONEncoder().encode(request)
        let (data, response) = try await send(
            method: "POST", url: Self.route("jobs/targets/resolve", on: base), body: body, locale: locale
        )
        guard response.statusCode == 200 else { throw Self.failure(status: response.statusCode, data: data) }
        return try JSONDecoder().decode(Resolution.self, from: data)
    }

    @discardableResult
    public func start(_ resolution: Resolution, manifests: [URL], locale: String,
                      at: Date = Date()) async throws -> CommandReceipt {
        let arguments = StartArguments(kind: resolution.target.kind, target: resolution.target,
                                       requestedAt: Self.milliseconds(at))
        return try await command(type: "start", arguments: arguments, manifests: manifests, locale: locale)
    }

    @discardableResult
    public func retry(_ download: Download, manifests: [URL], locale: String,
                      at: Date = Date()) async throws -> CommandReceipt {
        let arguments = RetryArguments(jobId: download.jobId, referenceId: download.referenceId,
                                       at: Self.milliseconds(at))
        return try await command(type: "retry", arguments: arguments, manifests: manifests, locale: locale)
    }

    @discardableResult
    public func cancel(_ download: Download, wholeRequest: Bool = false, manifests: [URL], locale: String,
                       at: Date = Date()) async throws -> CommandReceipt {
        let arguments = CancelArguments(requestId: wholeRequest ? download.requestId : nil,
                                        referenceId: wholeRequest ? nil : download.referenceId,
                                        at: Self.milliseconds(at))
        return try await command(type: "cancel", arguments: arguments, manifests: manifests, locale: locale)
    }

    private func read(base: URL, locale: String) async throws -> Snapshot? {
        let (data, response) = try await send(method: "GET", url: Self.route("jobs", on: base), locale: locale)
        guard response.statusCode != 404 else { return nil }
        guard response.statusCode == 200 else { throw Self.failure(status: response.statusCode, data: data) }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard snapshot.denJobs.minimumClientGeneration <= Self.nativeGeneration else {
            throw Failure.updateRequired(minimum: snapshot.denJobs.minimumClientGeneration)
        }
        guard snapshot.denJobs.version == 1, snapshot.denJobs.targetResolution == 1 else {
            throw Failure.invalidResponse
        }
        switch snapshot.denJobs.phase {
        case "freezing": throw Failure.cutoverInProgress
        case "active" where snapshot.denJobs.cutoverId != nil:
            selectedBase = base
            advertisement = snapshot.denJobs
            return snapshot
        default: return nil
        }
    }

    private struct StartArguments: Encodable {
        let kind: String
        let target: Target
        let requestedAt: Int64
    }
    private struct RetryArguments: Encodable {
        let jobId: String
        let referenceId: String
        let at: Int64
    }
    private struct CancelArguments: Encodable {
        let requestId: String?
        let referenceId: String?
        let at: Int64
    }
    private struct Command<Arguments: Encodable>: Encodable {
        let commandId: String
        let cutoverId: String
        let type: String
        let arguments: Arguments
    }

    private func command<Arguments: Encodable>(type: String, arguments: Arguments,
                                               manifests: [URL], locale: String) async throws -> CommandReceipt {
        let base = try await activeBase(manifests: manifests, locale: locale)
        guard let cutoverId = advertisement?.cutoverId else { throw Failure.legacy }
        let commandId = "cmd_native_" + UUID().uuidString.lowercased()
        let body = try JSONEncoder().encode(Command(commandId: commandId, cutoverId: cutoverId,
                                                   type: type, arguments: arguments))
        let url = Self.route("jobs", on: base)
        do {
            return try await postCommand(body, commandId: commandId, url: url, locale: locale)
        } catch let failure as Failure where failure == .unavailable {
            return try await recoverCommand(body, commandId: commandId, url: url, locale: locale)
        }
    }

    private func recoverCommand(_ body: Data, commandId: String, url: URL,
                                locale: String) async throws -> CommandReceipt {
        do {
            guard let selectedBase else { throw Failure.unavailable }
            let readURL = Self.route("jobs/commands/\(commandId)", on: selectedBase)
            let (data, response) = try await send(method: "GET", url: readURL, locale: locale)
            if response.statusCode == 200 { return try decodeReceipt(data) }
            guard response.statusCode == 404 else { throw Self.failure(status: response.statusCode, data: data) }
        } catch let readFailure as Failure where readFailure != .unavailable {
            throw readFailure
        } catch is CancellationError {
            throw CancellationError()
        } catch {}
        // The exact same payload and command id is safe to replay. Hearth either stores it once or returns the
        // stored result; a client never invents a replacement command after losing the first response.
        return try await postCommand(body, commandId: commandId, url: url, locale: locale)
    }

    private func postCommand(_ body: Data, commandId: String, url: URL,
                             locale: String) async throws -> CommandReceipt {
        do {
            let (data, response) = try await send(method: "POST", url: url, body: body, locale: locale)
            guard (200...299).contains(response.statusCode) else {
                throw Self.failure(status: response.statusCode, data: data)
            }
            let receipt = try decodeReceipt(data)
            guard receipt.commandId == commandId else { throw Failure.invalidResponse }
            return receipt
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.unavailable
        }
    }

    private func decodeReceipt(_ data: Data) throws -> CommandReceipt {
        let receipt = try JSONDecoder().decode(CommandReceipt.self, from: data)
        if let error = receipt.error { throw Failure.refused(error) }
        return receipt
    }

    private func activeBase(manifests: [URL], locale: String) async throws -> URL {
        let bases = Self.jobBases(manifests)
        if let selectedBase, advertisement?.phase == "active", bases.contains(selectedBase) { return selectedBase }
        selectedBase = nil
        advertisement = nil
        _ = try await read(manifests: manifests, locale: locale)
        guard let selectedBase else { throw Failure.legacy }
        return selectedBase
    }

    private func send(method: String, url: URL, body: Data? = nil,
                      locale: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("native", forHTTPHeaderField: "x-den-client")
        request.setValue(String(Self.nativeGeneration), forHTTPHeaderField: "x-den-client-generation")
        request.setValue(locale, forHTTPHeaderField: "x-den-interface-locale")
        do {
            return try await http.boundedData(for: request, maxBytes: 2 * 1024 * 1024)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.unavailable
        }
    }

    private struct ErrorBody: Decodable { let error: String?; let minimumClientGeneration: Int? }

    private static func failure(status: Int, data: Data) -> Failure {
        let body = try? JSONDecoder().decode(ErrorBody.self, from: data)
        if status == 426 { return .updateRequired(minimum: body?.minimumClientGeneration) }
        if status == 503, body?.error == "jobs_cutover_in_progress" { return .cutoverInProgress }
        if status == 404 { return .legacy }
        return body?.error.map(Failure.refused) ?? .unavailable
    }

    private static func jobBases(_ manifests: [URL]) -> [URL] {
        manifests.compactMap { manifest in
            guard var components = URLComponents(url: manifest, resolvingAgainstBaseURL: false) else { return nil }
            let parts = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard parts.count == 3, parts[0] == "den", parts[2] == "manifest.json",
                  !parts[1].isEmpty, !parts[1].hasPrefix("~") else { return nil }
            components.percentEncodedPath = "/\(parts[0])/\(parts[1])"
            components.query = nil
            components.fragment = nil
            return components.url
        }
    }

    private static func route(_ path: String, on base: URL) -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return base }
        let basePath = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast()) : components.percentEncodedPath
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        components.percentEncodedPath = "\(basePath)/\(trimmed)"
        return components.url ?? base
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
    }
}

private extension HearthJobsClient.Failure {
    var requiresFence: Bool {
        switch self {
        case .updateRequired, .cutoverInProgress: true
        case .legacy, .unavailable, .refused, .invalidResponse: false
        }
    }
}
