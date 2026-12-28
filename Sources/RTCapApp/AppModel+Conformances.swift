import Foundation
import RTCore
import RTModel
import RTASR
import RTTranslation
import RTStyle
import RTVerify
import RTPipeline
import RTUI
import RTProbes

// MARK: - 装配层一致性声明（阶段 4）
// AppModel 的门面成员已满足 RTUI 的 AppFacade 与 RTProbes 的 ProbeHost；
// 这里只声明遵循，不新增实现（协议要求的类型/签名如不匹配由编译器守门）。

@MainActor
extension AppModel: AppFacade {}

@MainActor
extension AppModel: ProbeHost {}
