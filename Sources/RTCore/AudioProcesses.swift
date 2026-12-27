import CoreAudio
import Foundation

/// Core Audio 的「进程对象」查询。
///
/// 存在的唯一原因:开启语音朗读后,App 自己的 TTS 输出会进入系统混音,
/// 而采集是「除黑名单外全收」的模式。不把朗读的来源进程拉黑,
/// 就会出现「识别自己的朗读 → 翻译 → 再朗读」的自激循环。
public enum AudioProcesses {

    public static func objectID(forPID pid: pid_t) -> AudioObjectID? {
        var pid = pid
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var objectID: AudioObjectID = 0
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr,
            UInt32(MemoryLayout<pid_t>.size), &pid,
            &size, &objectID)
        guard status == noErr, objectID != 0 else { return nil }
        return objectID
    }

    /// 当前所有有音频连接的进程对象
    public static func all() -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
            size > 0 else { return [] }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids
    }

    public static func bundleID(of objectID: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) { ptr -> OSStatus in
            AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    public static func pid(of objectID: AudioObjectID) -> pid_t? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<pid_t>.size)
        var value: pid_t = 0
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        guard status == noErr else { return nil }
        return value
    }

    /// 需要从采集里排除的进程:自己 + 系统语音合成。
    ///
    /// 语音合成有可能由独立守护进程渲染,只排除自己是不可靠的,
    /// 所以把 bundle id 明确属于语音合成的进程一并拉黑。
    public static func selfAndSpeechSynthesisIDs() -> [AudioObjectID] {
        var result: [AudioObjectID] = []
        if let me = objectID(forPID: getpid()) { result.append(me) }

        let ownBundle = Bundle.main.bundleIdentifier
        for id in all() {
            guard let bid = bundleID(of: id) else { continue }
            if let ownBundle, bid == ownBundle {
                if !result.contains(id) { result.append(id) }
                continue
            }
            let lowered = bid.lowercased()
            if lowered.contains("speechsynthesis") || lowered.hasPrefix("com.apple.speech") {
                if !result.contains(id) { result.append(id) }
            }
        }
        return result
    }

    /// 诊断用:列出当前所有音频进程
    public static func describeAll() -> [String] {
        all().compactMap { id in
            let bid = bundleID(of: id) ?? "?"
            let p = pid(of: id).map(String.init) ?? "?"
            return "id=\(id) pid=\(p) bundle=\(bid)"
        }
    }
}
