import SwiftUI

/// Keep both texts selectable. Users can copy a sentence from one side before
/// deciding. No action is the default return-key command.
struct CompareVersions<Actions:View>:View {
    let title:String
    let local:[String]
    let cloud:[String]
    let labels:[String]
    let explanation:String
    var secondTitle = "云端"
    @ViewBuilder let actions:() -> Actions
    @Environment(\.dismiss) private var dismiss

    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            Text(title).font(.title2.bold())
            HStack(spacing:16) {
                Label("这台 Mac",systemImage:"desktopcomputer").frame(maxWidth:.infinity,alignment:.leading)
                Label(secondTitle,systemImage:secondTitle == "云端" ? "icloud" : "clock.arrow.circlepath").frame(maxWidth:.infinity,alignment:.leading)
            }.font(.headline)
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:18) {
                    ForEach(labels.indices,id:\.self) { i in
                        if local.indices.contains(i), cloud.indices.contains(i), local[i] != cloud[i] {
                            Text(labels[i]).font(.callout.bold()).foregroundStyle(.secondary)
                            HStack(alignment:.top,spacing:16) {
                                value(local[i])
                                value(cloud[i])
                            }
                        }
                    }
                }.padding(.vertical,4)
            }
            Text(explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Button("稍后处理") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                actions()
            }
        }.padding(22).frame(minWidth:620,idealWidth:750,minHeight:420,idealHeight:520)
    }

    private func value(_ text:String) -> some View {
        Text(verbatim:text.isEmpty ? "（空）" : text)
            .textSelection(.enabled).lineSpacing(4).frame(maxWidth:.infinity,alignment:.leading)
            .padding(12).background(DeskStyle.muted,in:RoundedRectangle(cornerRadius:8))
    }
}

struct PictureComparison:View {
    let record:CaptureRecord
    @ObservedObject var model:WebsiteCapture
    @ObservedObject var vault:VaultSync
    @Environment(\.dismiss) private var dismiss
    @State private var error:String?

    var body:some View {
        if let remote = record.remoteConflict {
            CompareVersions(title:"同一张图片有两份修改",
                            local:[record.name,record.tags,record.note,record.ocrText ?? ""],
                            cloud:[remote.name,remote.tags,remote.note,remote.ocr],
                            labels:["名称","标签","备注","识别文字"],
                            explanation:error ?? (current ? "只更新这里列出的文字。未采用的版本留在本机，可在采集记录里恢复。采用本机版本后按同步设置上传。" : "内容已变动。请关闭后重新核对。")) {
                Button("采用云端版本") { choose(true) }.disabled(!current)
                Button("采用本机版本") { choose(false) }.disabled(!current)
            }
        }
    }
    private var current:Bool {
        model.records.contains(record) && !vault.isSyncing(record.id) &&
        !model.recognizing.contains(record.id) && record.state != "正在上传"
    }
    private func choose(_ remote:Bool) {
        guard model.resolve(record,useCloud:remote) else { error = model.message; return }
        if !remote { vault.enqueue([record.id],model:model,automaticRequest:true) }
        dismiss()
    }
}
