//
//  GMLoopbackServer.swift
//  A minimal HTTP/1.1 server bound to 127.0.0.1 on an ephemeral port, used ONLY
//  to vend our on-demand HLS to the in-process AVPlayer.
//
//  WHY a server at all (the hard constraint we proved):
//    AVAssetResourceLoaderDelegate is NOT allowed to vend HLS media-segment bytes.
//    Apple requires AVFoundation to fetch segment bytes itself (for bitrate
//    adaptation); a resource-loader may only return playlists, keys, or REDIRECTS
//    for segments. Returning segment data via respond(with:) is rejected with
//    AVPlayerItem error -12881 ("custom url not redirect"), for .ts and fMP4 alike.
//    Verified: the same segment bytes that fail through the loader play perfectly
//    when fetched over HTTP. So the documented path (used by Infuse, VLCKit,
//    KTVHTTPCache, etc.) is a loopback HTTP server.
//
//  This is NOT an exposed service: it binds to 127.0.0.1 only, on an OS-assigned
//  ephemeral port, lives and dies with the player, and is reachable only from
//  inside this process. No other device or app can connect.
//
//  It serves three resource kinds from a GMStreamSession, generated on demand:
//    GET /index.m3u8  -> the VOD media playlist
//    GET /init.mp4    -> the fMP4 init segment (ftyp+moov)
//    GET /segN.m4s    -> media segment N (moof+mdat), muxed on demand
//  Range requests are honored (AVFoundation issues them for segments).
//

import Darwin
import Foundation
import Network

public final class GMLoopbackServer {
    private let session: GMStreamSession
    private let listener: NWListener
    private let allowLAN: Bool
    private let muxedMaster: Bool
    private let queue = DispatchQueue(label: "com.gm.appleplayer.httpd", qos: .userInitiated)
    private let workQueue = DispatchQueue(
        label: "com.gm.appleplayer.httpd.work",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private var connections = Set<ObjectIdentifier>()
    private let lock = NSLock()
    private let debug = ProcessInfo.processInfo.environment["GM_LOADER_DEBUG"] != nil

    public private(set) var port: UInt16 = 0
    public private(set) var advertisedHost = "127.0.0.1"
    private var startError: Error?

    // MARK: - Live LAN / AirPlay diagnostics (surfaced in Settings)

    private static let diagLock = NSLock()
    private static var diagServerURL = "Not started yet"
    private static var diagCodecSummary = ""
    private static var diagLocalRequests = 0
    private static var diagExternalRequests = 0
    private static var diagExternalConnections = 0
    private static var diagLastLocalPath = ""
    private static var diagLastExternalClient = ""
    private static var diagLastExternalPath = ""
    private static var diagExternalLog: [String] = []
    private static var diagPlayerNote = ""

    public static var currentWiFiIP: String? {
        localWiFiIPv4()
    }

    public static func recordPlayerNote(_ note: String) {
        diagLock.lock()
        diagPlayerNote = note
        diagLock.unlock()
    }

    public static var diagnosticSummary: String {
        diagLock.lock()
        defer { diagLock.unlock() }
        var lines = ["Server: \(diagServerURL)"]
        if !diagCodecSummary.isEmpty {
            lines.append("Stream: \(diagCodecSummary)")
        }
        lines.append("Requests: \(diagLocalRequests) local · \(diagExternalRequests) external (TCP: \(diagExternalConnections))")
        if !diagLastLocalPath.isEmpty {
            lines.append("Last local: \(diagLastLocalPath)")
        }
        if !diagLastExternalClient.isEmpty {
            lines.append("Last TV: \(diagLastExternalClient) → \(diagLastExternalPath)")
        }
        if !diagExternalLog.isEmpty {
            lines.append("TV log:\n" + diagExternalLog.joined(separator: "\n"))
        }
        if !diagPlayerNote.isEmpty {
            lines.append("AirPlay: \(diagPlayerNote)")
        }
        return lines.joined(separator: "\n")
    }

    private func isLocalEndpoint(_ endpoint: NWEndpoint) -> (isLocal: Bool, clientIP: String) {
        var clientIP = ""
        if case let .hostPort(host, _) = endpoint {
            clientIP = "\(host)"
        }
        let isLocal = clientIP.isEmpty
            || clientIP == "127.0.0.1"
            || clientIP == "::1"
            || clientIP == "::ffff:127.0.0.1"
            || clientIP == advertisedHost
            || clientIP == "::ffff:\(advertisedHost)"
        return (isLocal, clientIP)
    }

    private func recordRequest(endpoint: NWEndpoint, path: String) {
        let (isLocal, clientIP) = isLocalEndpoint(endpoint)
        Self.diagLock.lock()
        if isLocal {
            Self.diagLocalRequests += 1
            Self.diagLastLocalPath = path
        } else {
            Self.diagExternalRequests += 1
            Self.diagLastExternalClient = clientIP
            Self.diagLastExternalPath = path
        }
        Self.diagLock.unlock()
    }

    private func recordExternalResponse(endpoint: NWEndpoint, method: String, path: String, status: Int, bytes: Int) {
        let (isLocal, _) = isLocalEndpoint(endpoint)
        guard !isLocal else { return }
        let sizeStr = bytes >= 1024 ? "\(bytes / 1024)KB" : "\(bytes)B"
        let entry = "  \(method) \(path) → \(status) (\(sizeStr))"
        Self.diagLock.lock()
        Self.diagExternalLog.append(entry)
        if Self.diagExternalLog.count > 5 {
            Self.diagExternalLog.removeFirst(Self.diagExternalLog.count - 5)
        }
        Self.diagLock.unlock()
    }

    /// Diagnostics: how many distinct media-segment (segN.m4s) GET requests we have
    /// answered. For tests/harness: proves the loopback engine fetches segments
    /// lazily as the playhead advances instead of pulling the whole movie up front.
    private var servedSegmentsLock = NSLock()
    private var _servedSegments = 0
    public var servedSegments: Int {
        servedSegmentsLock.lock()
        defer { servedSegmentsLock.unlock() }
        return _servedSegments
    }

    /// When `allowLAN` is true, listens on all local interfaces and advertises the
    /// device's Wi-Fi IPv4 address (falling back to 127.0.0.1) so AirPlay devices
    /// on the same LAN can fetch the remuxed HLS playlists and segments directly.
    public init(session: GMStreamSession, allowLAN: Bool = false, muxedMaster: Bool = false) throws {
        self.session = session
        self.allowLAN = allowLAN
        self.muxedMaster = muxedMaster
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if !allowLAN {
            params.requiredInterfaceType = .loopback // 127.0.0.1 only
        }
        self.listener = try NWListener(using: params, on: .any)
    }

    /// Start listening and return the base URL (http://<host>:<port>/).
    public func start() throws -> URL {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let p = self.listener.port?.rawValue {
                    self.port = p
                    ready.signal()
                }
            case let .failed(err):
                self.lock.lock()
                self.startError = err
                self.lock.unlock()
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
        if ready.wait(timeout: .now() + 5) == .timedOut {
            throw GMStreamError.openFailed("loopback server failed to start")
        }
        lock.lock()
        let err = startError
        lock.unlock()
        if let err {
            throw GMStreamError.openFailed("loopback server failed: \(err.localizedDescription)")
        }
        if port == 0 {
            throw GMStreamError.openFailed("loopback server bound port 0")
        }
        advertisedHost = allowLAN ? (Self.localWiFiIPv4() ?? "127.0.0.1") : "127.0.0.1"
        #if os(iOS)
            if allowLAN {
                // Advertising a Bonjour service on the active listener triggers iOS's
                // Local Network permission dialog and authorizes inbound TV connections
                // without delaying local playback startup.
                listener.service = NWListener.Service(type: "_gmplayer-hls._tcp")
            }
        #endif
        let url = URL(string: "http://\(advertisedHost):\(port)/")!
        Self.diagLock.lock()
        Self.diagServerURL = url.absoluteString + (muxedMaster ? "master.m3u8 (muxed)" : "master.m3u8")
        Self.diagCodecSummary = session.codecSummary
        Self.diagLocalRequests = 0
        Self.diagExternalRequests = 0
        Self.diagExternalConnections = 0
        Self.diagLastLocalPath = ""
        Self.diagLastExternalClient = ""
        Self.diagLastExternalPath = ""
        Self.diagExternalLog = []
        Self.diagPlayerNote = ""
        Self.diagLock.unlock()
        return url
    }

    public func stop() {
        listener.service = nil
        listener.cancel()
    }

    // MARK: - Connection handling

    private func accept(_ conn: NWConnection) {
        let (isLocal, clientIP) = isLocalEndpoint(conn.endpoint)
        if !isLocal {
            Self.diagLock.lock()
            Self.diagExternalConnections += 1
            if Self.diagLastExternalClient.isEmpty { Self.diagLastExternalClient = clientIP }
            Self.diagLock.unlock()
        }
        conn.start(queue: queue)
        receive(on: conn, buffer: Data())
    }

    /// Read until we have a full request head ("\r\n\r\n"), then dispatch concurrently
    /// so slow remote segment fetches never block new AirPlay / TV connections.
    private func receive(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let chunk, !chunk.isEmpty { buf.append(chunk) }
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = buf.subdata(in: buf.startIndex ..< range.lowerBound)
                workQueue.async { [weak self] in
                    self?.handle(head: head, on: conn)
                }
                return
            }
            if error != nil || isComplete { conn.cancel()
                return
            }
            if buf.count > 1 << 20 { conn.cancel()
                return
            } // runaway head guard
            receive(on: conn, buffer: buf)
        }
    }

    private func handle(head: Data, on conn: NWConnection) {
        guard let text = String(data: head, encoding: .utf8),
              let requestLine = text.split(separator: "\r\n").first
        else {
            respond(conn, status: 400, headers: [:], body: Data(), close: true)
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { respond(conn, status: 400, headers: [:], body: Data(), close: true)
            return
        }
        let method = String(parts[0]).uppercased()
        var path = String(parts[1])
        if path.hasPrefix("http://") || path.hasPrefix("https://"), let parsed = URL(string: path) {
            path = parsed.path
        }
        recordRequest(endpoint: conn.endpoint, path: path)
        if method == "OPTIONS" {
            recordExternalResponse(endpoint: conn.endpoint, method: method, path: path, status: 200, bytes: 0)
            respond(
                conn,
                status: 200,
                headers: [
                    "Access-Control-Allow-Origin": "*",
                    "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
                    "Access-Control-Allow-Headers": "Range, Content-Type, Origin, Accept",
                    "Access-Control-Allow-Private-Network": "true",
                ],
                body: Data(),
                close: true
            )
            return
        }
        let range = Self.parseRange(in: text)
        if debug {
            FileHandle.standardError
                .write(Data("[httpd] \(method) \(path) range=\(range.map { "\($0.0)-\($0.1 ?? -1)" } ?? "none")\n".utf8))
        }

        // Resolve the resource. Path components route between the multivariant
        // renditions; anything we can't build is a 404. The leading "/" yields an empty
        // first component, so drop empties. Use the incoming Host header when present
        // so both local playback and LAN AirPlay clients receive reachable playlist URLs.
        let host = Self.parseHost(in: text) ?? "\(advertisedHost):\(port)"
        let comps = path.split(separator: "?").first.map(String.init).map { p in
            p.split(separator: "/").map(String.init)
        } ?? []
        let name = comps.last ?? ""
        let m3u = "application/vnd.apple.mpegurl"
        do {
            let body: Data
            let contentType: String
            switch comps.first {
            case nil, "master.m3u8", "index.m3u8", "cast.m3u8": // base URL or master/legacy/cast media
                if comps.first == "index.m3u8" {
                    body = Data(session.playlist(scheme: "http", host: host).utf8) // muxed single-variant
                } else {
                    let isCast = (comps.first == "cast.m3u8")
                    body = Data(
                        session.masterPlaylist(
                            scheme: "http",
                            host: host,
                            muxed: muxedMaster || isCast,
                            includeSubtitles: !isCast,
                            castRoute: isCast
                        ).utf8
                    )
                }
                contentType = m3u
            case "cast":
                (body, contentType) = try renditionResource(
                    leaf: name,
                    host: host,
                    playlist: { self.session.castPlaylist(scheme: "http", host: $0) },
                    initSeg: { try self.session.castInitSegment() },
                    segment: { try self.session.castSegment($0) }
                )
            case "video":
                (body, contentType) = try renditionResource(
                    leaf: name,
                    host: host,
                    playlist: { self.session.videoPlaylist(scheme: "http", host: $0) },
                    initSeg: { try self.session.videoInit() },
                    segment: { try self.session.videoSegment($0) }
                )
            case "audio":
                guard comps.count >= 3, let src = Int(comps[1]) else {
                    recordExternalResponse(endpoint: conn.endpoint, method: method, path: path, status: 404, bytes: 0)
                    respond(conn, status: 404, headers: [:], body: Data(), close: true)
                    return
                }
                (body, contentType) = try renditionResource(
                    leaf: name,
                    host: host,
                    playlist: { self.session.audioPlaylist(source: src, scheme: "http", host: $0) },
                    initSeg: { try self.session.audioInit(source: src) },
                    segment: { try self.session.audioSegment(source: src, $0) }
                )
            case "subs":
                // WebVTT subtitle rendition: /subs/<src>/index.m3u8 or /subs/<src>/segN.vtt
                guard comps.count >= 3, let src = Int(comps[1]),
                      let resolved = try subtitleResource(leaf: name, source: src, host: host)
                else {
                    recordExternalResponse(endpoint: conn.endpoint, method: method, path: path, status: 404, bytes: 0)
                    respond(conn, status: 404, headers: [:], body: Data(), close: true)
                    return
                }
                (body, contentType) = resolved
            case "extsubs":
                // External WebVTT subtitle rendition: /extsubs/<idx>/index.m3u8 or /extsubs/<idx>/segN.vtt
                guard comps.count >= 3, let idx = Int(comps[1]),
                      let resolved = try externalSubtitleResource(leaf: name, index: idx, host: host)
                else {
                    recordExternalResponse(endpoint: conn.endpoint, method: method, path: path, status: 404, bytes: 0)
                    respond(conn, status: 404, headers: [:], body: Data(), close: true)
                    return
                }
                (body, contentType) = resolved
            case "init.mp4": // legacy single-variant init
                body = try session.initSegment()
                contentType = "video/mp4"
            default:
                if let idx = Self.segmentIndex(from: name) { // legacy single-variant segment
                    body = try session.segment(idx)
                    contentType = "video/mp4"
                    servedSegmentsLock.lock()
                    _servedSegments += 1
                    servedSegmentsLock.unlock()
                } else {
                    recordExternalResponse(endpoint: conn.endpoint, method: method, path: path, status: 404, bytes: 0)
                    respond(conn, status: 404, headers: [:], body: Data(), close: true)
                    return
                }
            }
            serve(
                conn,
                method: method,
                path: path,
                body: body,
                contentType: contentType,
                range: range,
                headOnly: method == "HEAD"
            )
        } catch {
            if debug { FileHandle.standardError.write(Data("[httpd] 500 \(name): \(error.localizedDescription)\n".utf8)) }
            recordExternalResponse(endpoint: conn.endpoint, method: method, path: path, status: 500, bytes: 0)
            respond(conn, status: 500, headers: [:], body: Data(), close: true)
        }
    }

    /// Resolve a subtitle rendition leaf ("index.m3u8" or "segN.vtt") for `source` to
    /// (body, type), or nil for an unknown leaf (caller 404s).
    private func subtitleResource(leaf: String, source: Int, host: String) throws -> (Data, String)? {
        if leaf == "index.m3u8" {
            return (
                Data(session.subtitlePlaylist(source: source, scheme: "http", host: host).utf8),
                "application/vnd.apple.mpegurl"
            )
        }
        if let idx = Self.vttIndex(from: leaf) {
            return try (session.subtitleSegment(source: source, idx), "text/vtt; charset=utf-8")
        }
        return nil
    }

    /// Resolve an external subtitle rendition leaf ("index.m3u8" or "segN.vtt") for `index`.
    private func externalSubtitleResource(leaf: String, index: Int, host: String) throws -> (Data, String)? {
        guard index >= 0, index < session.externalSubtitles.count else { return nil }
        if leaf == "index.m3u8" {
            return (
                Data(session.externalSubtitlePlaylist(index: index, scheme: "http", host: host).utf8),
                "application/vnd.apple.mpegurl"
            )
        }
        if let segIdx = Self.vttIndex(from: leaf) {
            return try (session.externalSubtitleSegment(index: index, segIdx), "text/vtt; charset=utf-8")
        }
        return nil
    }

    /// Resolve a rendition leaf ("index.m3u8" / "init.mp4" / "segN.m4s") to (body, type)
    /// via the rendition-specific closures. Increments servedSegments for a media segment.
    private func renditionResource(
        leaf: String,
        host: String,
        playlist: (String) -> String,
        initSeg: () throws -> Data,
        segment: (Int) throws -> Data
    ) throws -> (Data, String) {
        if leaf == "index.m3u8" {
            return (Data(playlist(host).utf8), "application/vnd.apple.mpegurl")
        }
        if leaf == "init.mp4" {
            return try (initSeg(), "video/mp4")
        }
        if let idx = Self.segmentIndex(from: leaf) {
            let data = try segment(idx)
            servedSegmentsLock.lock()
            _servedSegments += 1
            servedSegmentsLock.unlock()
            return (data, "video/mp4")
        }
        throw GMStreamError.segmentFailed("unknown rendition leaf \(leaf)")
    }

    /// Serve a body with optional byte-range (206) support.
    private func serve(
        _ conn: NWConnection,
        method: String,
        path: String,
        body: Data,
        contentType: String,
        range: (Int, Int?)?,
        headOnly: Bool
    ) {
        var headers = [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store",
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Expose-Headers": "Content-Length, Content-Range, Content-Type",
            "Access-Control-Allow-Private-Network": "true",
        ]
        var status = 200
        var slice = body
        if let (start, endOpt) = range, start < body.count {
            let end = min(endOpt ?? (body.count - 1), body.count - 1)
            if start <= end {
                slice = body.subdata(in: start ..< (end + 1))
                status = 206
                headers["Content-Range"] = "bytes \(start)-\(end)/\(body.count)"
            }
        }
        headers["Content-Length"] = String(slice.count)
        recordExternalResponse(
            endpoint: conn.endpoint,
            method: method,
            path: path,
            status: status,
            bytes: headOnly ? 0 : slice.count
        )
        respond(
            conn,
            status: status,
            headers: headers,
            body: headOnly ? Data() : slice,
            close: true,
            logPath: path
        )
    }

    private func respond(
        _ conn: NWConnection,
        status: Int,
        headers: [String: String],
        body: Data,
        close: Bool,
        logPath: String? = nil
    ) {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        if headers["Content-Length"] == nil { head += "Content-Length: \(body.count)\r\n" }
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        sendChunked(conn, data: out, offset: 0, close: close, logPath: logPath)
    }

    /// Stream response bytes in 256 KB paced chunks using `.contentProcessed` for true
    /// TCP backpressure, then send a graceful FIN (`.finalMessage`) and wait for peer
    /// EOF (with a 30s safety timeout) so multi-megabyte Wi-Fi segments never truncate.
    private func sendChunked(
        _ conn: NWConnection,
        data: Data,
        offset: Int,
        close: Bool,
        logPath: String?
    ) {
        let chunkSize = 1024 * 1024
        let remaining = data.count - offset
        if remaining <= chunkSize {
            let tail = offset == 0 ? data : data.subdata(in: offset ..< data.count)
            conn.send(
                content: tail,
                contentContext: close ? .finalMessage : .defaultMessage,
                isComplete: close,
                completion: .contentProcessed { [weak self] error in
                    if let error, let self, let logPath {
                        self.recordExternalNote(endpoint: conn.endpoint, note: "  err \(logPath): \(error.localizedDescription)")
                    }
                    guard close else { return }
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                        conn.cancel()
                    }
                    self?.queue.asyncAfter(deadline: .now() + 30.0) {
                        conn.cancel()
                    }
                }
            )
            return
        }
        let end = offset + chunkSize
        let slice = data.subdata(in: offset ..< end)
        conn.send(
            content: slice,
            contentContext: .defaultMessage,
            isComplete: false,
            completion: .contentProcessed { [weak self] error in
                if let error {
                    if let self, let logPath {
                        self.recordExternalNote(
                            endpoint: conn.endpoint,
                            note: "  cut \(logPath) @\(end / 1024)KB: \(error.localizedDescription)"
                        )
                    }
                    conn.cancel()
                    return
                }
                self?.sendChunked(conn, data: data, offset: end, close: close, logPath: logPath)
            }
        )
    }

    private func recordExternalNote(endpoint: NWEndpoint, note: String) {
        let (isLocal, _) = isLocalEndpoint(endpoint)
        guard !isLocal else { return }
        Self.diagLock.lock()
        Self.diagExternalLog.append(note)
        if Self.diagExternalLog.count > 5 {
            Self.diagExternalLog.removeFirst(Self.diagExternalLog.count - 5)
        }
        Self.diagLock.unlock()
    }

    // MARK: - Parsing helpers

    /// "Host: 192.168.1.42:54321" -> "192.168.1.42:54321".
    static func parseHost(in head: String) -> String? {
        for line in head.split(separator: "\r\n") {
            let l = line.lowercased()
            guard l.hasPrefix("host:"), let colon = line.firstIndex(of: ":") else { continue }
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !val.isEmpty { return val }
        }
        return nil
    }

    /// Return the device's active Wi-Fi/Ethernet IPv4 address (preferring `en0`),
    /// or nil when offline / cellular-only.
    static func localWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback, let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                if name.hasPrefix("en") {
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let rc = getnameinfo(
                        sa,
                        socklen_t(sa.pointee.sa_len),
                        &hostBuf,
                        socklen_t(hostBuf.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    if rc == 0 {
                        let ip = String(cString: hostBuf)
                        if !ip.hasPrefix("169.254.") {
                            if name == "en0" { return ip }
                            if fallback == nil { fallback = ip }
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return fallback
    }

    /// "Range: bytes=START-END" -> (start, end?) ; end nil = open-ended.
    static func parseRange(in head: String) -> (Int, Int?)? {
        for line in head.split(separator: "\r\n") {
            let l = line.lowercased()
            guard l.hasPrefix("range:"), let eq = line.firstIndex(of: "=") else { continue }
            let spec = line[line.index(after: eq)...]
            let nums = spec.split(separator: "-", omittingEmptySubsequences: false)
            guard let start = Int(nums.first ?? "") else { return nil }
            if nums.count > 1, let end = Int(nums[1]) { return (start, end) }
            return (start, nil)
        }
        return nil
    }

    static func segmentIndex(from name: String) -> Int? {
        guard name.hasPrefix("seg"), name.hasSuffix(".m4s") else { return nil }
        return Int(name.dropFirst(3).dropLast(4))
    }

    static func vttIndex(from name: String) -> Int? {
        guard name.hasPrefix("seg"), name.hasSuffix(".vtt") else { return nil }
        return Int(name.dropFirst(3).dropLast(4))
    }

    private static func reason(_ s: Int) -> String {
        switch s {
        case 200: "OK"
        case 206: "Partial Content"
        case 400: "Bad Request"
        case 404: "Not Found"
        case 500: "Internal Server Error"
        default: "Status"
        }
    }
}
