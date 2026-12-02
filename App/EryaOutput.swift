import CoreImage
import Foundation
import Network
import VideoToolbox

/// 张雪 ZXJC（尔雅 EryaNet）面板的输出规格。
/// 我们上报自己的画面尺寸，仪表回 13 字节 OK 定死宽高/帧率/码率，编码按仪表说的来。
struct EryaProfile: Equatable {
    let width: Int
    let height: Int
    let fps: Int
    let label: String

    static let zxjc = EryaProfile(width: 1280, height: 720, fps: 25, label: "张雪 ZXJC")

    var encodeWidth: Int { width - width % 2 }
    var encodeHeight: Int { height % 2 == 0 ? height : height + 1 }
    var title: String { "\(width)×\(height)" }
}

/// 张雪仪表投屏输出：把 CarPlay 的 H.264 解回像素、缩放到仪表尺寸重新编码，
/// 再按尔雅协议（TCP 11111 镜像 / 11113 控制）主动推流。
final class EryaOutput {
    private let queue: DispatchQueue
    private var session: Session?

    init(name: String = "erya") {
        queue = DispatchQueue(label: "CarWithin.\(name)", qos: .userInitiated)
    }

    deinit { stop() }

    func start(localAddress: String, targetAddress: String, profile: EryaProfile,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void) {
        stop()
        let next = Session(queue: queue, target: targetAddress, profile: profile,
                           onState: onState, onLog: onLog, requestKeyframe: requestKeyframe)
        session = next
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let target: String
        let profile: EryaProfile
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private let startedAt = ProcessInfo.processInfo.systemUptime
        private var encodeWidth: Int
        private var encodeHeight: Int
        private var fps: Int
        private var bitrate: Int
        private var panel: EryaWire.Panel?
        private var encoder: H264Encoder?
        private var decoder: TailingH264Decoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var status = ""
        private var mirror: NWConnection?
        private var control: NWConnection?
        private var inbox = Data()
        private var attempts = 0
        private var handshakeTimer: DispatchSourceTimer?
        private var pushTimer: DispatchSourceTimer?
        private var heartbeatTimer: DispatchSourceTimer?
        private var retries = 0
        private var framesSent = 0
        private var acks = 0
        private var lastAckAt = 0.0
        private var firstFramePending = true

        init(queue: DispatchQueue, target: String, profile: EryaProfile,
             onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.target = target
            self.profile = profile
            self.encodeWidth = profile.encodeWidth
            self.encodeHeight = profile.encodeHeight
            self.fps = profile.fps
            self.bitrate = 3_000_000
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        private var active: Bool { lock.withLock { !cancelled } }

        func start() {
            report("正在连接\(profile.label)仪表…")
            queue.async { [self] in openMirror() }
        }

        func cancel() {
            lock.withLock { cancelled = true; acceptingFrames = false }
            queue.async { [self] in
                if let connection = mirror {
                    connection.send(content: EryaWire.frame(opcode: EryaWire.functionMirrorStop, payload: Data()),
                                    completion: .contentProcessed { _ in })
                }
                teardown(retry: false)
                report("已停止投屏")
            }
        }

        // MARK: 连接

        private func tcpParameters() -> NWParameters {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.prohibitedInterfaceTypes = [.cellular]
            return parameters
        }

        private func openMirror() {
            guard active else { return }
            guard let port = NWEndpoint.Port(rawValue: EryaWire.mirrorPort) else { return }
            let connection = NWConnection(host: NWEndpoint.Host(target), port: port, using: tcpParameters())
            mirror = connection
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.report("已连上 \(self.target):\(EryaWire.mirrorPort)，正在协商画面…")
                    self.beginHandshake()
                case .failed(let error):
                    self.fail("镜像端口连接失败：\(error.localizedDescription)")
                case .waiting(let error):
                    self.onLog?("镜像端口等待网络：\(error.localizedDescription)")
                default:
                    break
                }
            }
            connection.start(queue: queue)
            receiveMirror(connection)
            openControl()
        }

        private func openControl() {
            guard active, control == nil, let port = NWEndpoint.Port(rawValue: EryaWire.controlPort) else { return }
            let connection = NWConnection(host: NWEndpoint.Host(target), port: port, using: tcpParameters())
            control = connection
            connection.stateUpdateHandler = { [weak self] state in
                if case .ready = state { self?.onLog?("EY 控制通道已连上（\(self?.target ?? ""):\(EryaWire.controlPort)）") }
            }
            connection.start(queue: queue)
            receiveControl(connection)
        }

        private func receiveMirror(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.inbox.append(data)
                    self.consumeInbox()
                }
                if let error {
                    self.onLog?("镜像收包结束：\(error.localizedDescription)")
                    if self.active { self.fail("镜像连接中断") }
                    return
                }
                if complete { return }
                self.receiveMirror(connection)
            }
        }

        /// 控制通道只读不写：车端下行 JSON 全部读掉，投屏本身不依赖它。
        private func receiveControl(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
                guard let self else { return }
                if let data, !data.isEmpty, data.count > 16 {
                    self.onLog?("EY 控制下行 \(data.count) 字节")
                }
                if error != nil || complete { return }
                self.receiveControl(connection)
            }
        }

        private func beginHandshake() {
            attempts = 0
            tickHandshake()
            handshakeTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.tickHandshake() }
            handshakeTimer = timer
            timer.resume()
        }

        private func tickHandshake() {
            guard active else { return }
            guard panel == nil else {
                handshakeTimer?.cancel(); handshakeTimer = nil
                return
            }
            attempts += 1
            guard attempts <= 15 else {
                handshakeTimer?.cancel(); handshakeTimer = nil
                fail("15 次 MIRROR_START 都没拿到 OK，请重启仪表后再试")
                return
            }
            send(mirror, EryaWire.mirrorStart(width: profile.width, height: profile.height))
        }

        private func send(_ connection: NWConnection?, _ data: Data) {
            guard let connection else { return }
            connection.send(content: data, completion: .contentProcessed { _ in })
        }

        // MARK: 收包

        private func consumeInbox() {
            while active {
                if let head = inbox.first {
                    if head == 0x4F {
                        guard inbox.count >= 13 else { return }
                        let body = inbox.subdata(in: 2..<13)
                        inbox.removeFirst(13)
                        if panel == nil, let parsed = EryaWire.panel(from: body) { adopt(parsed) }
                        continue
                    }
                    if head == 0x54 {
                        guard inbox.count >= 15 else { return }
                        inbox.removeFirst(15)
                        continue
                    }
                }
                guard inbox.count >= 12, let length = EryaWire.payloadLength(head: inbox.prefix(12)) else { return }
                guard inbox.count >= 12 + length else { return }
                let opcode = EryaWire.opcode(inbox.prefix(12)) ?? 0
                let payload = inbox.subdata(in: 12..<(12 + length))
                inbox.removeFirst(12 + length)
                if opcode == EryaWire.functionAck {
                    acks += 1
                    lastAckAt = ProcessInfo.processInfo.systemUptime
                    if acks <= 2 || acks % 200 == 0 {
                        onLog?("尔雅 ACK \(String(decoding: payload.prefix(80), as: UTF8.self))")
                    }
                } else if opcode == EryaWire.functionSize {
                    onLog?("仪表要求改宽高：\(String(decoding: payload, as: UTF8.self))")
                } else {
                    onLog?("尔雅回包 func=\(opcode) len=\(payload.count)")
                }
            }
        }

        private func adopt(_ parsed: EryaWire.Panel) {
            handshakeTimer?.cancel(); handshakeTimer = nil
            panel = parsed
            let width = parsed.landscapeWidth > 0 ? parsed.landscapeWidth : parsed.portraitWidth
            let height = parsed.landscapeHeight > 0 ? parsed.landscapeHeight : parsed.portraitHeight
            encodeWidth = EryaWire.even(width)
            encodeHeight = EryaWire.even(height)
            fps = parsed.fps
            bitrate = max(parsed.kbps, 800) * 1000
            onLog?("尔雅面板：竖屏 \(parsed.portraitWidth)×\(parsed.portraitHeight) · 横屏 \(parsed.landscapeWidth)×\(parsed.landscapeHeight) · \(parsed.fps)fps · \(parsed.kbps)kbps")
            report("仪表参数 \(encodeWidth)×\(encodeHeight) @\(fps)fps \(parsed.kbps)kbps，等待画面…")
            startPush()
            startHeartbeat()
        }

        // MARK: 推流

        private func startPush() {
            pushTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let rate = max(5, min(60, fps))
            timer.schedule(deadline: .now(), repeating: .milliseconds(Int(1000 / Double(rate))))
            timer.setEventHandler { [weak self] in self?.tickPush() }
            pushTimer = timer
            timer.resume()
        }

        private func tickPush() {
            guard active, panel != nil else { return }
            guard let image = latest else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard let frame = encode(image, at: now, forceKeyframe: firstFramePending) else { return }
            if frame.isKeyframe { firstFramePending = false }
            let stamp = Int((now - startedAt) * 1000)
            send(mirror, EryaWire.video(stampMS: stamp, h264: frame.data))
            framesSent += 1
            if framesSent == 5 { report("正在投屏 · \(encodeWidth)×\(encodeHeight) · 尔雅(TCP)") }
            if framesSent % 200 == 0 { onLog?("尔雅已送 \(framesSent) 帧 · ACK \(acks)") }
        }

        private func startHeartbeat() {
            heartbeatTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 12, repeating: .seconds(12))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                guard self.acks > 0 else {
                    self.onLog?("尔雅面板未回 ACK（该车型可能不回包，不影响推送）")
                    return
                }
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.lastAckAt > 12 {
                    self.onLog?("尔雅 12 秒没有 ACK，车端可能已退出投屏")
                    self.lastAckAt = now
                }
            }
            heartbeatTimer = timer
            timer.resume()
        }

        private func fail(_ message: String) {
            guard active else { return }
            onLog?("\(profile.label)输出失败：\(message)")
            report("\(profile.label)：\(message)")
            teardown(retry: true)
        }

        private func teardown(retry: Bool) {
            handshakeTimer?.cancel(); handshakeTimer = nil
            pushTimer?.cancel(); pushTimer = nil
            heartbeatTimer?.cancel(); heartbeatTimer = nil
            mirror?.cancel(); mirror = nil
            control?.cancel(); control = nil
            inbox.removeAll()
            encoder?.invalidate(); encoder = nil
            decoder?.invalidate(); decoder = nil
            waitingForIDR = true
            lastKeyframe = -.infinity
            firstFramePending = true
            lock.withLock {
                queued = 0
                skipping = false
                latest = nil
            }
            guard active, retry else { return }
            retries += 1
            guard retries <= 5 else {
                report("\(profile.label)：多次连不上仪表，请确认仪表停在「手机互联」页")
                return
            }
            report("\(profile.label)：3 秒后重连（第 \(retries) 次）")
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.active else { return }
                self.openMirror()
            }
        }

        // MARK: CarPlay 码流 → 像素

        func append(_ data: Data, keyframe: Bool) {
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { waitingForIDR = true }
                    } else { picture.append(unit) }
                }
                if waitingForIDR {
                    guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                    guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                        requestKeyframe()
                        return
                    }
                    decoder?.invalidate()
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] image in
                            guard let self else { return }
                            self.lock.withLock { self.decoded = image }
                        }, failure: { [weak self] error in
                            guard let self else { return }
                            self.lock.withLock { self.decodeError = error }
                        })
                    waitingForIDR = false
                }
                guard let decoder, !picture.isEmpty else { return }
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                decoder.waitForFrames()
                let (image, error) = lock.withLock {
                    defer { decoded = nil; decodeError = nil }
                    return (decoded, decodeError)
                }
                if let error { throw error }
                if let image { latest = image }
            } catch {
                decoder?.invalidate()
                decoder = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                logCodecFailure("解码", error)
                requestKeyframe()
            }
        }

        // MARK: 像素 → 尔雅码流

        private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            do {
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    encoder = try H264Encoder(width: encodeWidth, height: encodeHeight,
                                              fps: fps, bitrate: bitrate) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    lastKeyframe = -.infinity
                }
                guard let encoder else { return nil }
                let stamp = CMTime(seconds: now, preferredTimescale: 1_000_000)
                try encoder.encode(try fittedImage(image), presentationTime: stamp,
                                   forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                encoder.complete()
                let result = lock.withLock {
                    defer { encoded = nil }
                    return encoded
                }
                let frame = try result?.get()
                if frame?.isKeyframe == true { lastKeyframe = now }
                return frame
            } catch H264EncoderError.frameDropped {
                return nil
            } catch {
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lock.withLock { encoded = nil }
                logCodecFailure("编码", error)
                return nil
            }
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = encodeWidth, height = encodeHeight
            if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                             [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw ConfigurationError("无法分配\(profile.label)缩放画面（\(status)）")
            }
            let source = CIImage(cvPixelBuffer: image)
            let scale = min(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: (CGFloat(height) - scaled.extent.height) / 2))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            compositor.render(positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog?("\(profile.label)\(stage)恢复：\(error.localizedDescription)") }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }
    }
}
