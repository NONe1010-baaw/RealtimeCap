import Foundation

/// 字幕画布的屏幕绑定策略（纯逻辑，便于多屏/拔屏单测）。
/// 规则：一旦绑定到某块屏就固定跟随它，绝不因为鼠标移走而换屏；
/// 绑定屏被拔掉时才按「用户保存的屏 → 主屏 → 第一块可用屏」迁移。
public enum ScreenBindingPolicy {
    /// 解析本次应使用的屏幕 ID；返回值一定来自 `availableIDs`（若列表非空）。
    public static func resolve(boundID: UInt32?,
                               savedID: UInt32?,
                               availableIDs: [UInt32],
                               mainID: UInt32?) -> UInt32? {
        guard !availableIDs.isEmpty else { return nil }
        if let boundID, availableIDs.contains(boundID) {
            return boundID
        }
        if let savedID, availableIDs.contains(savedID) {
            return savedID
        }
        if let mainID, availableIDs.contains(mainID) {
            return mainID
        }
        return availableIDs.first
    }
}
