import Foundation

struct PublishResult: Sendable {
    let postId: String
    let username: String
    let slideCount: Int
    let imageCount: Int
    let videoCount: Int
    let postType: String
    let hostSummary: String
}

struct OAuthExchangeResult: Sendable {
    let accessToken: String
    let account: InstagramAccount
}

struct ImgBBTestResult: Sendable {
    let valid: Bool
    let message: String
}

struct MetaApiError: LocalizedError {
    let statusCode: Int
    let errorCode: Int?
    let errorSubcode: Int?
    let isTransient: Bool
    let userMessage: String
    let rawSummary: String

    var isDownloadTimeout: Bool {
        errorSubcode == 2207003 || errorSubcode == 2207052 || errorCode == -2
    }

    var errorDescription: String? { rawSummary }
}

struct ImgBBRejectionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class InstagramPublisher {
    private static let apiBase = "https://graph.facebook.com/v27.0"
    private static let imgbbUploadURL = "https://api.imgbb.com/1/upload"
    private static let defaultRedirectURI = "https://example.com/"

    private let mediaProcessor: MediaProcessor
    private let session: URLSession
    private let videoSession: URLSession
    private let lock = NSLock()
    private var activePublishTasks: [UUID: URLSessionTask] = [:]

    init(mediaProcessor: MediaProcessor) {
        self.mediaProcessor = mediaProcessor

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 180
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)

        let vConfig = URLSessionConfiguration.default
        vConfig.timeoutIntervalForRequest = 300
        vConfig.timeoutIntervalForResource = 300
        vConfig.waitsForConnectivity = false
        self.videoSession = URLSession(configuration: vConfig)
    }

    /// Immediately aborts all active publish HTTP requests & uploads at the socket level.
    func cancelActivePublishCalls() {
        lock.lock()
        let tasks = Array(activePublishTasks.values)
        activePublishTasks.removeAll()
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _task: URLSessionTask?
        private var cancelled = false

        func set(_ task: URLSessionTask) {
            lock.lock()
            let shouldCancel = cancelled
            _task = task
            lock.unlock()
            if shouldCancel { task.cancel() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let task = _task
            lock.unlock()
            task?.cancel()
        }
    }

    private func executeCancellable(
        _ request: URLRequest,
        using targetSession: URLSession,
        trackForPublish: Bool
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let taskId = UUID()
        let box = TaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let dataTask = targetSession.dataTask(with: request) { [weak self] data, response, error in
                    if trackForPublish {
                        self?.lock.lock()
                        self?.activePublishTasks.removeValue(forKey: taskId)
                        self?.lock.unlock()
                    }
                    if let nsErr = error as NSError?, nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if let error {
                        cont.resume(throwing: error)
                        return
                    }
                    guard let httpResp = response as? HTTPURLResponse else {
                        cont.resume(throwing: NSError(
                            domain: "TallDeck.Network",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP response"]
                        ))
                        return
                    }
                    cont.resume(returning: (data ?? Data(), httpResp))
                }
                box.set(dataTask)
                if trackForPublish {
                    lock.lock()
                    activePublishTasks[taskId] = dataTask
                    lock.unlock()
                }
                dataTask.resume()
            }
        } onCancel: {
            box.cancel()
            if trackForPublish {
                lock.lock()
                let t = activePublishTasks.removeValue(forKey: taskId)
                lock.unlock()
                t?.cancel()
            }
        }
    }

    func verifyMetaToken(_ token: String, trackForPublish: Bool = false) async throws -> InstagramAccount {
        let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            throw NSError(domain: "TallDeck", code: 10, userInfo: [NSLocalizedDescriptionKey: "Access token is empty."])
        }

        let response = try await igRequest(
            token: clean,
            method: "GET",
            endpoint: "me/assigned_instagram_accounts",
            queryParams: ["fields": "id,username"],
            trackForPublish: trackForPublish,
            onLog: { _, _ in }
        )

        guard let dataArr = response["data"] as? [[String: Any]], let first = dataArr.first,
              let id = first["id"] as? String else {
            throw NSError(
                domain: "TallDeck",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Token is valid, but Meta returned no assigned Instagram accounts. Accept your Tester Invite on instagram.com and re-check your account in the Login URL."]
            )
        }
        let username = (first["username"] as? String) ?? "instagram_user"
        return InstagramAccount(id: id, username: username)
    }

    func exchangeOAuthRedirectURL(redirectURL: String, appId: String, appSecret: String) async throws -> OAuthExchangeResult {
        let cleanURL = redirectURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAppId = appId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = appSecret.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleanAppId.isEmpty, !cleanSecret.isEmpty else {
            throw NSError(domain: "TallDeck", code: 12, userInfo: [NSLocalizedDescriptionKey: "Enter both your Meta App ID and App Secret."])
        }
        guard let components = URLComponents(string: cleanURL),
              let code = components.queryItems?.first(where: { $0.name == "code" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty else {
            throw NSError(
                domain: "TallDeck",
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "Could not find ?code=... in the pasted URL. Copy the full address bar URL from example.com without refreshing."]
            )
        }

        var json = try await callOAuthExchange(appId: cleanAppId, appSecret: cleanSecret, code: code, redirectURI: Self.defaultRedirectURI)
        if json["error"] != nil {
            let serialized = String(describing: json)
            if serialized.localizedCaseInsensitiveContains("redirect_uri") {
                json = try await callOAuthExchange(appId: cleanAppId, appSecret: cleanSecret, code: code, redirectURI: nil)
            }
        }

        guard let token = (json["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            let errObj = json["error"] as? [String: Any]
            let errMsg = (errObj?["message"] as? String) ?? String(describing: json)
            throw NSError(domain: "TallDeck", code: 14, userInfo: [NSLocalizedDescriptionKey: "Token exchange failed: \(errMsg)"])
        }

        let account = try await verifyMetaToken(token)
        return OAuthExchangeResult(accessToken: token, account: account)
    }

    private func callOAuthExchange(appId: String, appSecret: String, code: String, redirectURI: String?) async throws -> [String: Any] {
        var comps = URLComponents(string: "\(Self.apiBase)/oauth/access_token")!
        var items = [
            URLQueryItem(name: "client_id", value: appId),
            URLQueryItem(name: "client_secret", value: appSecret),
            URLQueryItem(name: "code", value: code),
        ]
        if let redirectURI {
            items.append(URLQueryItem(name: "redirect_uri", value: redirectURI))
        }
        comps.queryItems = items

        var req = URLRequest(url: comps.url!)
        req.httpMethod = "GET"
        req.setValue("close", forHTTPHeaderField: "Connection")

        let (data, resp) = try await executeCancellable(req, using: session, trackForPublish: false)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "TallDeck", code: resp.statusCode, userInfo: [NSLocalizedDescriptionKey: "Unexpected Meta response (HTTP \(resp.statusCode))"])
        }
        return json
    }

    func testImgbbKey(_ apiKey: String) async -> ImgBBTestResult {
        let clean = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            return ImgBBTestResult(valid: false, message: "Enter an ImgBB API key first.")
        }

        var comps = URLComponents(string: Self.imgbbUploadURL)!
        comps.queryItems = [URLQueryItem(name: "key", value: clean)]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "GET"
        req.setValue("close", forHTTPHeaderField: "Connection")

        do {
            let (data, resp) = try await executeCancellable(req, using: session, trackForPublish: false)
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let errObj = json?["error"] as? [String: Any]
            let errCode = (errObj?["code"] as? Int) ?? -1
            let errMsg = (errObj?["message"] as? String) ?? "HTTP \(resp.statusCode)"
            if errCode == 130 {
                return ImgBBTestResult(valid: true, message: "ImgBB API key verified & IP is unblocked (code 130 check passed).")
            } else {
                return ImgBBTestResult(valid: false, message: "ImgBB responded with code \(errCode): \(errMsg)")
            }
        } catch {
            return ImgBBTestResult(valid: false, message: "Network error reaching ImgBB: \(error.localizedDescription)")
        }
    }

    func publishDeck(
        slides: [DeckSlide],
        caption: String,
        token: String,
        imgbbKey: String?,
        normalizeVideos: Bool,
        onProgress: @escaping @Sendable (_ stage: String, _ detail: String, _ currentSlide: Int, _ totalSlides: Int, _ progress: Double) -> Void,
        onLog: @escaping @Sendable (String, LogLevel) -> Void
    ) async throws -> PublishResult {
        guard !slides.isEmpty else {
            throw NSError(domain: "TallDeck", code: 20, userInfo: [NSLocalizedDescriptionKey: "Select at least 1 photo or video."])
        }
        guard slides.count <= MediaProcessor.maxItems else {
            throw NSError(domain: "TallDeck", code: 21, userInfo: [NSLocalizedDescriptionKey: "Maximum \(MediaProcessor.maxItems) slides allowed."])
        }

        let hasImages = slides.contains { $0.kind == .image }
        let cleanImgbbKey = imgbbKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if hasImages && cleanImgbbKey.isEmpty {
            throw NSError(
                domain: "TallDeck",
                code: 22,
                userInfo: [NSLocalizedDescriptionKey: "An ImgBB API key is required to publish photos. Add your free ImgBB key in the Setup tab (videos upload directly to Meta)."]
            )
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("talldeck_run_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            onLog("Cleaned up temporary local files.", .info)
        }

        var usedHosts: [String] = []
        func addHost(_ host: String) {
            if !usedHosts.contains(host) { usedHosts.append(host) }
        }

        let total = slides.count
        let isCarousel = total > 1

        try Task.checkCancellation()
        onProgress("Authenticating", "Verifying connected Instagram account…", 0, total, 0.04)
        let account = try await verifyMetaToken(token, trackForPublish: true)
        try Task.checkCancellation()
        onLog("Logged in as @\(account.username) (ID: \(account.id))", .success)

        // 1. Prepare all images & videos locally
        var prepared: [(MediaKind, URL)] = []
        for (index, slide) in slides.enumerated() {
            try Task.checkCancellation()
            let slideNum = index + 1
            let prepProgress = 0.05 + (0.25 * Double(slideNum) / Double(total))
            onProgress("Preparing Media", "Processing slide \(slideNum) of \(total) (\(slide.displayName))…", slideNum, total, prepProgress)
            let url: URL
            if slide.kind == .image {
                url = try mediaProcessor.prepareImage(slide: slide, slideNumber: slideNum, totalSlides: total, outDir: tempDir, onLog: onLog)
            } else {
                url = try await mediaProcessor.prepareVideo(
                    slide: slide,
                    slideNumber: slideNum,
                    totalSlides: total,
                    isCarousel: isCarousel,
                    normalizeVideo: normalizeVideos,
                    outDir: tempDir,
                    onLog: onLog
                )
            }
            prepared.append((slide.kind, url))
        }

        let imageCount = prepared.filter { $0.0 == .image }.count
        let videoCount = prepared.filter { $0.0 == .video }.count
        let postType: String
        let parentId: String

        if !isCarousel {
            let (kind, fileURL) = prepared[0]
            if kind == .image {
                postType = "SINGLE PHOTO"
                onProgress("Staging Photo", "Uploading 9:16 photo to Instagram…", 1, 1, 0.55)
                parentId = try await stageImageOnMeta(
                    token: token,
                    igUserId: account.id,
                    imgURL: fileURL,
                    imgbbKey: cleanImgbbKey,
                    isCarouselItem: false,
                    caption: caption,
                    prefix: "",
                    onHostUsed: addHost,
                    onLog: onLog
                )
                onProgress("Processing", "Waiting for Instagram container to finish…", 1, 1, 0.80)
                try await waitForContainer(token: token, containerId: parentId, label: "Photo", isVideo: false, onLog: onLog)
            } else {
                postType = "REEL"
                addHost("Meta Direct")
                onProgress("Uploading Reel", "Creating Meta resumable upload session…", 1, 1, 0.45)
                onLog("Creating Reel upload session on Meta…", .info)
                var body: [String: Any] = ["media_type": "REELS", "upload_type": "resumable"]
                if !caption.isEmpty { body["caption"] = caption }
                let sessionResp = try await igRequest(
                    token: token,
                    method: "POST",
                    endpoint: "\(account.id)/media",
                    jsonBody: body,
                    trackForPublish: true,
                    onLog: onLog
                )
                guard let cid = sessionResp["id"] as? String else {
                    throw NSError(domain: "TallDeck", code: 23, userInfo: [NSLocalizedDescriptionKey: "Missing container id from Meta"])
                }
                parentId = cid
                let uploadURI = (sessionResp["uri"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? "https://rupload.facebook.com/ig-api-upload/v27.0/\(parentId)"
                onProgress("Uploading Reel", "Streaming MP4 directly to Meta…", 1, 1, 0.65)
                onLog("Uploading video directly to Meta…", .info)
                try await uploadVideoResumable(token: token, uploadURI: uploadURI, fileURL: fileURL, onLog: onLog)
                onProgress("Transcoding Reel", "Waiting for Instagram to process video…", 1, 1, 0.82)
                try await waitForContainer(token: token, containerId: parentId, label: "Reel", isVideo: true, onLog: onLog)
            }
        } else {
            if videoCount > 0 && imageCount > 0 {
                postType = "MIXED CAROUSEL"
            } else if videoCount > 0 {
                postType = "VIDEO CAROUSEL"
            } else {
                postType = "PHOTO CAROUSEL"
            }

            var childItems: [(MediaKind, String)] = []
            for (index, item) in prepared.enumerated() {
                try Task.checkCancellation()
                let slideNum = index + 1
                let (kind, fileURL) = item
                let prefix = "[\(slideNum)/\(total)] "
                let stageProgress = 0.30 + (0.42 * Double(slideNum) / Double(total))

                if kind == .image {
                    onProgress("Staging Carousel", "Uploading image slide \(slideNum) of \(total)…", slideNum, total, stageProgress)
                    let cid = try await stageImageOnMeta(
                        token: token,
                        igUserId: account.id,
                        imgURL: fileURL,
                        imgbbKey: cleanImgbbKey,
                        isCarouselItem: true,
                        caption: "",
                        prefix: prefix,
                        onHostUsed: addHost,
                        onLog: onLog
                    )
                    childItems.append((.image, cid))
                } else {
                    addHost("Meta Direct")
                    onProgress("Staging Carousel", "Streaming video slide \(slideNum) of \(total) directly to Meta…", slideNum, total, stageProgress)
                    onLog("\(prefix)Creating video upload session on Meta…", .info)
                    let sessionResp = try await igRequest(
                        token: token,
                        method: "POST",
                        endpoint: "\(account.id)/media",
                        jsonBody: ["media_type": "VIDEO", "is_carousel_item": true, "upload_type": "resumable"],
                        trackForPublish: true,
                        onLog: onLog
                    )
                    guard let cid = sessionResp["id"] as? String else {
                        throw NSError(domain: "TallDeck", code: 24, userInfo: [NSLocalizedDescriptionKey: "Missing video container id from Meta"])
                    }
                    let uploadURI = (sessionResp["uri"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? "https://rupload.facebook.com/ig-api-upload/v27.0/\(cid)"
                    onLog("\(prefix)Uploading video directly to Meta…", .info)
                    try await uploadVideoResumable(token: token, uploadURI: uploadURI, fileURL: fileURL, onLog: onLog)
                    childItems.append((.video, cid))
                }

                if slideNum < total {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }

            onProgress("Verifying Slides", "Waiting for Instagram to process all \(total) slides…", total, total, 0.78)
            onLog("Waiting for Instagram to finish processing slides…", .info)
            for (index, child) in childItems.enumerated() {
                try Task.checkCancellation()
                let slideNum = index + 1
                try await waitForContainer(
                    token: token,
                    containerId: child.1,
                    label: "Slide \(slideNum) (\(child.0.rawValue))",
                    isVideo: child.0 == .video,
                    onLog: onLog
                )
            }

            onProgress("Building Carousel", "Assembling \(total)-slide carousel container…", total, total, 0.88)
            onLog("Creating parent carousel container…", .info)
            var carouselBody: [String: Any] = [
                "media_type": "CAROUSEL",
                "children": childItems.map { $0.1 }.joined(separator: ","),
            ]
            if !caption.isEmpty { carouselBody["caption"] = caption }

            let carousel = try await igRequest(
                token: token,
                method: "POST",
                endpoint: "\(account.id)/media",
                jsonBody: carouselBody,
                trackForPublish: true,
                onLog: onLog
            )
            guard let pid = carousel["id"] as? String else {
                throw NSError(domain: "TallDeck", code: 25, userInfo: [NSLocalizedDescriptionKey: "Missing carousel parent id from Meta"])
            }
            parentId = pid
            try await waitForContainer(token: token, containerId: parentId, label: "Carousel", isVideo: videoCount > 0, onLog: onLog)
        }

        try Task.checkCancellation()
        onProgress("Publishing", "Publishing final post to @\(account.username)…", total, total, 0.95)
        onLog("Publishing to Instagram…", .info)
        let published = try await igRequest(
            token: token,
            method: "POST",
            endpoint: "\(account.id)/media_publish",
            jsonBody: ["creation_id": parentId],
            trackForPublish: true,
            onLog: onLog
        )
        let postId = (published["id"] as? String) ?? parentId
        onLog("DONE! Published post ID: \(postId)", .success)

        return PublishResult(
            postId: postId,
            username: account.username,
            slideCount: total,
            imageCount: imageCount,
            videoCount: videoCount,
            postType: postType,
            hostSummary: usedHosts.isEmpty ? "Meta Direct" : usedHosts.joined(separator: " + ")
        )
    }

    private func stageImageOnMeta(
        token: String,
        igUserId: String,
        imgURL: URL,
        imgbbKey: String,
        isCarouselItem: Bool,
        caption: String,
        prefix: String,
        onHostUsed: (String) -> Void,
        onLog: @escaping @Sendable (String, LogLevel) -> Void
    ) async throws -> String {
        var lastError: Error?

        for uploadCycle in 1...2 {
            try Task.checkCancellation()
            onLog(
                uploadCycle == 1 ? "\(prefix)Uploading image to ImgBB…" : "  → Re-uploading image to ImgBB for fresh URL…",
                uploadCycle == 1 ? .info : .warn
            )
            let hostedURL = try await uploadToImgbb(fileURL: imgURL, apiKey: imgbbKey, onLog: onLog)

            // Brief CDN settle pause before Meta fetches the URL
            try await Task.sleep(nanoseconds: 1_500_000_000)

            var payload: [String: Any] = ["image_url": hostedURL]
            if isCarouselItem {
                payload["is_carousel_item"] = true
            } else if !caption.isEmpty {
                payload["caption"] = caption
            }

            for metaTry in 1...2 {
                try Task.checkCancellation()
                do {
                    onLog(metaTry == 1 ? "\(prefix)Sending image to Instagram…" : "  → Retrying Instagram fetch from ImgBB…", metaTry == 1 ? .info : .warn)
                    let resp = try await igRequest(
                        token: token,
                        method: "POST",
                        endpoint: "\(igUserId)/media",
                        jsonBody: payload,
                        trackForPublish: true,
                        onLog: onLog
                    )
                    guard let cid = resp["id"] as? String else {
                        throw NSError(domain: "TallDeck", code: 30, userInfo: [NSLocalizedDescriptionKey: "Missing image container id from Meta"])
                    }
                    onHostUsed("ImgBB")
                    return cid
                } catch let e as MetaApiError {
                    if !e.isDownloadTimeout { throw e }
                    lastError = e
                    if metaTry < 2 {
                        onLog("  → Meta timed out fetching from ImgBB (2207003). Waiting 5s…", .warn)
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                    } else if uploadCycle < 2 {
                        onLog("  → Meta still timed out (2207003). Waiting 4s before re-uploading…", .warn)
                        try await Task.sleep(nanoseconds: 4_000_000_000)
                    }
                }
            }
        }

        throw NSError(
            domain: "TallDeck",
            code: 31,
            userInfo: [NSLocalizedDescriptionKey: "Could not stage \(imgURL.lastPathComponent) on Instagram via ImgBB: \(lastError?.localizedDescription ?? "Unknown error")"]
        )
    }

    private func uploadToImgbb(fileURL: URL, apiKey: String, onLog: @escaping @Sendable (String, LogLevel) -> Void) async throws -> String {
        var comps = URLComponents(string: Self.imgbbUploadURL)!
        comps.queryItems = [
            URLQueryItem(name: "key", value: apiKey),
            URLQueryItem(name: "expiration", value: "1800"),
        ]
        let fileData = try Data(contentsOf: fileURL)
        var lastErr = "Unknown error"

        for attempt in 1...3 {
            try Task.checkCancellation()
            do {
                let boundary = "Boundary-\(UUID().uuidString)"
                var body = Data()
                body.append("--\(boundary)\r\n".data(using: .utf8)!)
                body.append("Content-Disposition: form-data; name=\"image\"; filename=\"\(fileURL.lastPathComponent)\"\r\n".data(using: .utf8)!)
                body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
                body.append(fileData)
                body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

                var req = URLRequest(url: comps.url!)
                req.httpMethod = "POST"
                req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                req.setValue("close", forHTTPHeaderField: "Connection")
                req.httpBody = body

                let (data, resp) = try await executeCancellable(req, using: session, trackForPublish: true)
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                if (200...299).contains(resp.statusCode), (json?["success"] as? Bool) == true,
                   let dataObj = json?["data"] as? [String: Any],
                   let hosted = (dataObj["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let parsed = URL(string: hosted), parsed.scheme?.lowercased() == "https" {
                    return hosted
                }
                if let errObj = json?["error"] as? [String: Any] {
                    let code = (errObj["code"] as? Int) ?? -1
                    let msg = (errObj["message"] as? String) ?? "Rejected"
                    throw ImgBBRejectionError(message: "ImgBB code \(code): \(msg)")
                }
                lastErr = "HTTP \(resp.statusCode)"
            } catch is CancellationError {
                throw CancellationError()
            } catch let rej as ImgBBRejectionError {
                throw rej
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastErr = error.localizedDescription
            }

            if attempt < 3 {
                let waitSec = 3 * attempt
                onLog("  → ImgBB retry \(attempt)/3 (\(lastErr)). Waiting \(waitSec)s…", .warn)
                try await Task.sleep(nanoseconds: UInt64(waitSec) * 1_000_000_000)
            }
        }
        throw NSError(domain: "TallDeck", code: 32, userInfo: [NSLocalizedDescriptionKey: "ImgBB upload failed for \(fileURL.lastPathComponent): \(lastErr)"])
    }

    private func uploadVideoResumable(
        token: String,
        uploadURI: String,
        fileURL: URL,
        onLog: @escaping @Sendable (String, LogLevel) -> Void
    ) async throws {
        guard let parsed = URL(string: uploadURI),
              parsed.scheme?.lowercased() == "https",
              let host = parsed.host?.lowercased(),
              (host == "rupload.facebook.com" || host.hasSuffix(".facebook.com") || host.hasSuffix(".instagram.com")) else {
            throw NSError(domain: "TallDeck", code: 33, userInfo: [NSLocalizedDescriptionKey: "Refused unexpected video upload host"])
        }

        let fileData = try Data(contentsOf: fileURL)
        var lastErr = "Unknown error"

        for attempt in 1...4 {
            try Task.checkCancellation()
            do {
                var req = URLRequest(url: parsed)
                req.httpMethod = "POST"
                req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
                req.setValue("0", forHTTPHeaderField: "offset")
                req.setValue("\(fileData.count)", forHTTPHeaderField: "file_size")
                req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                req.setValue("close", forHTTPHeaderField: "Connection")
                req.httpBody = fileData

                let (data, resp) = try await executeCancellable(req, using: videoSession, trackForPublish: true)
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                if (200...299).contains(resp.statusCode), (json?["success"] as? Bool) == true {
                    return
                }
                let debugMsg = (json?["debug_info"] as? [String: Any])?["message"] as? String
                let errMsg = (json?["error"] as? [String: Any])?["message"] as? String
                lastErr = debugMsg ?? errMsg ?? "HTTP \(resp.statusCode)"
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastErr = error.localizedDescription
            }

            if attempt < 4 {
                let waitSec = 4 * attempt
                onLog("  → Video upload retry \(attempt)/4 (\(lastErr)). Waiting \(waitSec)s…", .warn)
                try await Task.sleep(nanoseconds: UInt64(waitSec) * 1_000_000_000)
            }
        }
        throw NSError(domain: "TallDeck", code: 34, userInfo: [NSLocalizedDescriptionKey: "Direct Meta video upload failed for \(fileURL.lastPathComponent): \(lastErr)"])
    }

    private func igRequest(
        token: String,
        method: String,
        endpoint: String,
        queryParams: [String: String] = [:],
        jsonBody: [String: Any]? = nil,
        trackForPublish: Bool,
        onLog: @escaping @Sendable (String, LogLevel) -> Void
    ) async throws -> [String: Any] {
        let trimmed = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var comps = URLComponents(string: "\(Self.apiBase)/\(trimmed)")!
        if !queryParams.isEmpty {
            comps.queryItems = queryParams.map { URLQueryItem(name: $0.key, value: $0.value) }
        }

        for attempt in 1...5 {
            try Task.checkCancellation()
            do {
                var req = URLRequest(url: comps.url!)
                req.httpMethod = method.uppercased()
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue("close", forHTTPHeaderField: "Connection")
                if method.uppercased() == "POST" {
                    req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody ?? [:])
                }

                let (data, resp) = try await executeCancellable(req, using: session, trackForPublish: trackForPublish)
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw NSError(domain: "TallDeck", code: resp.statusCode, userInfo: [NSLocalizedDescriptionKey: "Non-JSON response from Meta (HTTP \(resp.statusCode))"])
                }

                if (200...299).contains(resp.statusCode), json["error"] == nil {
                    return json
                }

                let err = json["error"] as? [String: Any]
                let isTransient = (err?["is_transient"] as? Bool) ?? false
                if isTransient && attempt < 5 {
                    let waitSec = 4 * attempt
                    onLog("  → Meta transient error, retrying in \(waitSec)s…", .warn)
                    try await Task.sleep(nanoseconds: UInt64(waitSec) * 1_000_000_000)
                    continue
                }

                let msg = ((err?["error_user_msg"] as? String).flatMap { $0.isEmpty ? nil : $0 })
                    ?? ((err?["message"] as? String).flatMap { $0.isEmpty ? nil : $0 })
                    ?? "Meta API error (HTTP \(resp.statusCode))"
                let code = err?["code"] as? Int
                let subcode = err?["error_subcode"] as? Int
                throw MetaApiError(
                    statusCode: resp.statusCode,
                    errorCode: code,
                    errorSubcode: subcode,
                    isTransient: isTransient,
                    userMessage: msg,
                    rawSummary: "Instagram API Error (\(resp.statusCode)): \(msg) (code=\(code.map(String.init) ?? "nil"), subcode=\(subcode.map(String.init) ?? "nil"))"
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let metaErr as MetaApiError {
                throw metaErr
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if attempt == 5 {
                    throw NSError(domain: "TallDeck", code: 35, userInfo: [NSLocalizedDescriptionKey: "Network error calling Meta API: \(error.localizedDescription)"])
                }
                let waitSec = 3 * attempt
                onLog("  → Meta network retry \(attempt)/5 (\(error.localizedDescription)). Waiting \(waitSec)s…", .warn)
                try await Task.sleep(nanoseconds: UInt64(waitSec) * 1_000_000_000)
            }
        }
        throw NSError(domain: "TallDeck", code: 36, userInfo: [NSLocalizedDescriptionKey: "Exhausted retries contacting Meta API."])
    }

    private func waitForContainer(
        token: String,
        containerId: String,
        label: String,
        isVideo: Bool,
        onLog: @escaping @Sendable (String, LogLevel) -> Void
    ) async throws {
        let maxPolls = isVideo ? 100 : 40
        let intervalNs: UInt64 = isVideo ? 3_000_000_000 : 2_000_000_000

        for poll in 1...maxPolls {
            try Task.checkCancellation()
            let status = try await igRequest(
                token: token,
                method: "GET",
                endpoint: containerId,
                queryParams: ["fields": "status_code,status"],
                trackForPublish: true,
                onLog: onLog
            )
            let code = (status["status_code"] as? String) ?? ""
            if code == "FINISHED" || code == "PUBLISHED" { return }
            if code == "ERROR" || code == "EXPIRED" {
                let detail = (status["status"] as? String) ?? code
                throw NSError(domain: "TallDeck", code: 37, userInfo: [NSLocalizedDescriptionKey: "\(label) failed on Instagram: \(detail) (\(code))"])
            }
            if isVideo && poll % 5 == 0 {
                onLog("  … still processing \(label) (\(code))", .info)
            }
            try await Task.sleep(nanoseconds: intervalNs)
        }
        throw NSError(domain: "TallDeck", code: 38, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(label) (\(containerId))."])
    }
}
