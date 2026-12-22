import Foundation
import Vision

/// This session belongs to one isolated catalog child. No preferences, old keychains or user Codex home.
struct StudioTransport {
    private var secret=""
    private var authorized=[String:String]()
    mutating func prepare(_ body:inout [String:Any]) {
        guard (body["method"] as? String)=="aiSetup", var p=body["params"] as? [String:Any] else{return}
        secret=p.removeValue(forKey:"sessionKey") as? String ?? ""
        body["params"]=p
        authorized=[:]
        if p["confirmed"] as? Bool==true && p["enabled"] as? Bool==true {
            for k in ["provider","model","endpoint"]{authorized[k]=p[k] as? String ?? ""}
        }
    }

    func respond(_ msg:[String:Any],resources:URL) -> [String:Any] {
        guard let cfg=msg["broker"] as? [String:Any],let data=msg["evidence"] as? [String:Any],
              let provider=cfg["provider"] as? String else{return [:]}
        if provider=="offline" {return recognize(data)}
        let onDevice=provider=="mlx"
        #if PLAYERQA
        guard onDevice || (provider=="local" && (cfg["endpoint"] as? String)?.hasPrefix("http://127.0.0.1:")==true) else{return [:]}
        #endif
        guard ["deepseek","kimi","bailian","custom","local","codex","mlx"].contains(provider),
              authorized["provider"]==provider, authorized["model"]==cfg["model"] as? String,
              authorized["endpoint"]==cfg["endpoint"] as? String else{return [:]}
        let script=resources.appendingPathComponent(onDevice ? "frame/v2/model_local.py" : "frame/v2/provider.py")
        let dir=URL(fileURLWithPath:"/private/tmp").appendingPathComponent("frame-model-"+UUID().uuidString)
        do{
            try FileManager.default.createDirectory(at:dir.appendingPathComponent("tmp"),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            defer{try? FileManager.default.removeItem(at:dir)}
            let raw=try JSONSerialization.data(withJSONObject:["config":cfg,"evidence":data,"sessionKey":secret])
            let p=Process(), input=Pipe(),output=Pipe()
            p.currentDirectoryURL=dir
            p.executableURL=URL(fileURLWithPath:"/usr/bin/sandbox-exec")
            p.arguments=["-D","HOMEBASE="+FileManager.default.homeDirectoryForCurrentUser.path,
                         "-D","TEMP="+dir.path,"-D","SCRIPT="+script.path,
                         "-f",resources.appendingPathComponent("provider.sb").path,
                         "/opt/homebrew/bin/python3","-IBS",script.path]
            if onDevice {
                let home=FileManager.default.homeDirectoryForCurrentUser
                let adjacent=resources.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build-workbench-support")
                let installed=home.appendingPathComponent(".local/share/mora/models/build-workbench-support")
                let base=FileManager.default.fileExists(atPath:installed.appendingPathComponent("model/model.safetensors").path) ? installed:adjacent
                p.arguments=["-D","HOMEBASE="+home.path,"-D","TEMP="+dir.path,"-D","SCRIPT="+script.path,
                             "-D","PYBASE="+home.appendingPathComponent(".local/share/uv/python").path,
                             "-D","MODELBASE="+base.path,"-f",resources.appendingPathComponent("mlx.sb").path,
                             base.appendingPathComponent("mlx/bin/python").path,"-IB",script.path,base.appendingPathComponent("model").path]
            }
            p.environment=["HOME":dir.path,"TMPDIR":dir.appendingPathComponent("tmp").path,
                           "PATH":"/opt/homebrew/bin:/usr/bin:/bin","LANG":"en_US.UTF-8"]
            p.standardInput=input;p.standardOutput=output;p.standardError=FileHandle.nullDevice
            try p.run()
            defer{if p.isRunning {p.terminate()}}
            try input.fileHandleForWriting.write(contentsOf:raw)
            try input.fileHandleForWriting.close()
            let bytes=output.fileHandleForReading.readDataToEndOfFile()
            return try JSONSerialization.jsonObject(with:bytes) as? [String:Any] ?? [:]
        }catch{return [:]}
    }

    private func recognize(_ data:[String:Any])->[String:Any] {
        var tags=[String](),words=[String]()
        let translation=["sunset sunrise":"晨昏","sunset_sunrise":"晨昏","art":"艺术","illustration":"插画","mountain":"山地","sky":"天空","sea":"海洋","ocean":"海洋","water":"水景","beach":"海滩","coast":"海岸","sunset":"日落","nature":"自然","outdoor":"户外","landscape":"风景","forest":"森林","tree":"树木","cloud":"云层","desert":"沙漠","lake":"湖泊","cliff":"悬崖","snow":"雪景","rock":"岩石","horizon":"地平线"]
        for image in (data["images"] as? [String] ?? []).prefix(3){
            guard let bytes=Data(base64Encoded:image) else {continue}
            let objects=VNClassifyImageRequest()
            let ocr=VNRecognizeTextRequest()
            ocr.recognitionLanguages=["zh-Hans","en-US"]
            ocr.recognitionLevel = .accurate
            do {try VNImageRequestHandler(data:bytes,options:[:]).perform([objects,ocr])}catch{continue}
            for match in (objects.results ?? []).filter({$0.confidence>0.15}).prefix(4) {
                let name=translation[match.identifier] ?? match.identifier.replacingOccurrences(of:"_",with:" ")
                if !tags.contains(name){tags.append(name)}
            }
            for t in (ocr.results ?? []).prefix(4) {
                if let text=t.topCandidates(1).first?.string,!words.contains(text){words.append(text)}
            }
        }
        let title=words.first ?? (tags.contains("晨昏") ? "晨昏风景" : tags.prefix(2).joined(separator:"与"))
        return ["title":title,"tags":Array(tags.prefix(6)),"reason":"本机 Vision 画面分类与文字识别，建议人工核对",
                "summary":(words+tags).prefix(8).joined(separator:"，")]
    }
}
