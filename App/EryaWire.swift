import Foundation

/// 尔雅网络（EryaNet）镜像线格式 —— 张雪 ZXJC 面板用的新版。
///
/// 包头 12 字节：`AA BB CC | func | 4B 保留 | 4B 长度(小端)`，后面跟负载。
/// 功能码：0 视频、1 音频、2 SSID、3 密码、4 开始镜像、5 停止镜像、6 改宽高、15 ACK。
/// 仪表回包：`'O','K'` + 11 字节（竖屏宽高、横屏宽高、fps、kbps，全部小端）。
enum EryaWire {
    /// 镜像码流端口（TCP）
    static let mirrorPort: UInt16 = 11111
    /// `EY` JSON 控制端口（TCP）
    static let controlPort: UInt16 = 11113

    static let functionVideo: UInt8 = 0
    static let functionAudio: UInt8 = 1
    static let functionMirrorStart: UInt8 = 4
    static let functionMirrorStop: UInt8 = 5
    static let functionSize: UInt8 = 6
    static let functionAck: UInt8 = 15

    /// 仪表协商出来的画面参数。
    struct Panel {
        let portraitWidth: Int
        let portraitHeight: Int
        let landscapeWidth: Int
        let landscapeHeight: Int
        let fps: Int
        let kbps: Int
    }

    static func even(_ value: Int) -> Int { value % 2 == 0 ? value : value + 1 }

    static func frame(opcode: UInt8, payload: Data) -> Data {
        var out = Data(capacity: 12 + payload.count)
        out.append(contentsOf: [0xAA, 0xBB, 0xCC, opcode, 0, 0, 0, 0])
        let length = UInt32(payload.count)
        out.append(contentsOf: [
            UInt8(length & 0xFF),
            UInt8((length >> 8) & 0xFF),
            UInt8((length >> 16) & 0xFF),
            UInt8((length >> 24) & 0xFF)
        ])
        out.append(payload)
        return out
    }

    /// MIRROR_START：短边 2B 小端 + 长边 2B 小端（我们自己的画面尺寸）。
    static func mirrorStart(width: Int, height: Int) -> Data {
        let short = UInt16(min(width, height) & 0xFFFF)
        let long = UInt16(max(width, height) & 0xFFFF)
        var payload = Data(capacity: 4)
        payload.append(contentsOf: [UInt8(short & 0xFF), UInt8((short >> 8) & 0xFF),
                                    UInt8(long & 0xFF), UInt8((long >> 8) & 0xFF)])
        return frame(opcode: functionMirrorStart, payload: payload)
    }

    /// 视频帧：4B 毫秒时间戳（小端，自本次开流起算）+ Annex-B 码流。
    static func video(stampMS: Int, h264: Data) -> Data {
        let stamp = UInt32(truncatingIfNeeded: stampMS)
        var payload = Data(capacity: 4 + h264.count)
        payload.append(contentsOf: [
            UInt8(stamp & 0xFF),
            UInt8((stamp >> 8) & 0xFF),
            UInt8((stamp >> 16) & 0xFF),
            UInt8((stamp >> 24) & 0xFF)
        ])
        payload.append(h264)
        return frame(opcode: functionVideo, payload: payload)
    }

    /// 解析 `'O','K'` 之后的 11 字节。
    static func panel(from bytes: Data) -> Panel? {
        guard bytes.count >= 11 else { return nil }
        let value = [UInt8](bytes.prefix(11))
        func u16(_ index: Int) -> Int { Int(value[index]) | (Int(value[index + 1]) << 8) }
        let portraitWidth = even(u16(0))
        let portraitHeight = even(u16(2))
        let landscapeWidth = even(u16(4))
        let landscapeHeight = even(u16(6))
        let fpsRaw = Int(value[8])
        let kbps = u16(9)
        guard portraitWidth > 0 || landscapeWidth > 0, (portraitHeight > 0 || landscapeHeight > 0) else { return nil }
        return Panel(portraitWidth: portraitWidth, portraitHeight: portraitHeight,
                     landscapeWidth: landscapeWidth, landscapeHeight: landscapeHeight,
                     fps: (5...60).contains(fpsRaw) ? fpsRaw : 25,
                     kbps: kbps > 0 ? kbps : 3000)
    }

    /// 从 12 字节头里取负载长度（小端）。
    static func payloadLength(head: Data) -> Int? {
        guard head.count >= 12 else { return nil }
        let value = [UInt8](head.prefix(12))
        guard value[0] == 0xAA, value[1] == 0xBB, value[2] == 0xCC else { return nil }
        let length = Int(value[8]) | (Int(value[9]) << 8) | (Int(value[10]) << 16) | (Int(value[11]) << 24)
        guard length >= 0, length <= 8 * 1024 * 1024 else { return nil }
        return length
    }

    static func opcode(_ head: Data) -> UInt8? {
        guard head.count >= 4 else { return nil }
        return [UInt8](head.prefix(4))[3]
    }
}
