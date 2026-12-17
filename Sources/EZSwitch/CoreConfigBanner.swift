import SwiftUI

/// 前端镜像的配置状态条：核心未连接时提示只读；写入核心失败时显示原因并可关闭。
/// 核心宿主（本地模式）下既不会只读也没有异步失败，条目恒为空。
struct CoreConfigStatusBanner: View {
    @ObservedObject var store: ConfigStore

    var body: some View {
        if !store.isEditable || store.configSaveError != nil {
            VStack(alignment: .leading, spacing: 4) {
                if !store.isEditable {
                    Label(CoreConfigSync.offlineMessage, systemImage: "network.slash")
                        .font(.caption)
                        .foregroundStyle(AppDesign.warning)
                }
                if let error = store.configSaveError {
                    HStack(alignment: .top, spacing: 8) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppDesign.danger)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        Button {
                            store.configSaveError = nil
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.borderless)
                        .help("关闭")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
    }
}
