import SwiftUI
import AppKit
import WebKit
import P2PCore

struct ArchiveStatus {
    var frozen=false
    var capture=""
    var counts=[String:Int]()
    var reason=""
    var ready=false
    init() {}
    init?(_ value:Any?) {
        guard let reply=value as? [String:Any],
              let active=reply["active"] as? String, ["v1","v2"].contains(active) else{return nil}
        frozen=active=="v1"
        ready=true
        reason=reply["reason"] as? String ?? ""
        if let data=reply["source"] as? [String:Any] {
            capture=data["digest"] as? String ?? ""
            counts=data.compactMapValues{$0 as? Int}
        }
    }
}
extension MoraFrameHost {
    func readArchiveStatus(){
        request("engineStatus",[:]){[weak self] result,error in
            guard let self,let model=self.model else{return}
            guard let status=ArchiveStatus(result) else{
                model.archiveError="片库服务暂未连接，请重试。";return
            }
            model.archiveStatus=status
            model.archiveError=""
            if status.frozen {model.framePage="classic"}
        }
    }
    func switchArchive(_ finished:@escaping (Bool)->Void){
        guard let model,!model.archiveBusy else{finished(false);return}
        guard !model.isSubmittingDownload, !model.tasks.contains(where:{[TaskFilter.active, .waiting].contains(TaskFilter.category(for:$0))}),
              library.playback.currentID==nil else{
            model.archiveError="播放或传输结束后才能切换。";finished(false);return
        }
        let old=model.archiveStatus
        model.archiveBusy=true;model.archiveError=""
        Task {
            _ = try? await FrameShare.shared.request("stop")
            self.changeVersion(old,model,finished)
        }
    }
    private func changeVersion(_ old:ArchiveStatus,_ model:AppModel,_ finished:@escaping(Bool)->Void){
        request("switchEngine",["active":old.frozen ? "v2":"v1","confirm":true,"source":old.capture,"repair":old.reason=="v2-open-failed" && old.frozen]){[weak self] value,error in
            guard let self,let model=self.model else{finished(false);return}
            model.archiveBusy=false
            guard let next=ArchiveStatus(value),next.frozen != old.frozen else{
                switch error{
                case "busy":model.archiveError="请先完成或停止扫描与整理任务。"
                case "v2-open-failed":model.archiveError="V2 暂时无法打开，已保留快照和当前资料。"
                default:model.archiveError="核对失败，未切换。请检查快照和片库状态。"
                }
                finished(false);return
            }
            model.archiveStatus=next
            model.framePage=next.frozen ? "classic":"v2"
            if !FrameProfile.verifying{UserDefaults.standard.set(model.framePage,forKey:"frame.page")}
            self.library.web.reload()
            finished(true)
        }
    }
}

struct ArchiveVersions: View {
    @ObservedObject var model:AppModel
    @Environment(\.dismiss) var dismiss
    private var status:ArchiveStatus{model.archiveStatus}
    var body:some View{
        VStack(alignment:.leading,spacing:16){
            HStack {
                Label("片库版本",systemImage:"externaldrive.badge.timemachine").font(.title2.bold())
                Spacer()
                Text(FrameProfile.version).font(.caption).foregroundStyle(MoraStyle.muted)
            }
            Divider()
            Text(status.frozen ? "正在查看 0.5.3 只读快照":"正在使用 Frame V2").font(.headline)
                .foregroundStyle(MoraStyle.coral)
            Text(status.frozen ? "快照仅供核对。回到 V2 后会继续使用原来的编辑和下载记录。" :
                 "V2 保存当前的整理结果。切到快照后，可以查看导入前的资料。")
            if !status.capture.isEmpty {
                Text("导入时的资料").font(.headline)
                Grid(alignment:.leading,horizontalSpacing:22,verticalSpacing:9){
                    GridRow{number("媒体", "records");number("收藏","favorites");number("系列","series")}
                    GridRow{number("封面","covers");number("历史候选","candidates");number("整理草稿","drafts")}
                }
                Text("相同指纹的 \(status.counts["pairs"] ?? 0) 组位置保留原记录。快照不含视频，原片可在片源管理中单独接入。")
                    .font(.callout).foregroundStyle(MoraStyle.muted)
            } else if status.ready {
                Text("当前使用新建片库，没有旧版快照。").foregroundStyle(MoraStyle.muted)
            }
            if !status.reason.isEmpty {Text("V2 索引未能打开，已切换到只读快照。重建会保留旧索引，使用当前 V2 档案恢复资料和收藏，播放进度将重新开始。").foregroundStyle(MoraStyle.coral)}
            if !model.archiveError.isEmpty {Text(model.archiveError).foregroundStyle(MoraStyle.coral)}
            Divider()
            HStack{
                if model.archiveBusy {ProgressView().controlSize(.small)}
                Spacer()
                Button("关闭"){dismiss()}.keyboardShortcut(.cancelAction)
                if !status.ready {Button("重试"){model.frame.readArchiveStatus()}}
                else if !status.capture.isEmpty{
                    Button(status.frozen ? (status.reason.isEmpty ? "返回 Frame V2":"重建索引并返回 V2"):"切到 0.5.3 只读快照"){
                        model.frame.switchArchive{if $0 {dismiss()}}
                    }.keyboardShortcut(.defaultAction).accessibilityIdentifier("switch-archive")
                }
            }.disabled(model.archiveBusy)
        }.padding(24).frame(width:486).fixedSize(horizontal:false,vertical:true)
            .background(MoraStyle.ink).foregroundStyle(MoraStyle.paper).preferredColorScheme(.dark)
            .interactiveDismissDisabled(model.archiveBusy)
    }
    @ViewBuilder func number(_ title:String,_ k:String)->some View{
        HStack{Text(title).foregroundStyle(MoraStyle.muted);Spacer();Text("\(status.counts[k] ?? 0)").monospacedDigit()}
    }
}
