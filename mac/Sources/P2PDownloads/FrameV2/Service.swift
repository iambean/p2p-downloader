import Foundation

/// Owns only the child started for this window. No Frame shared socket or installed helper.
final class LibraryProcess {
    let instance: URL
    let root: URL
    let resources: URL
    private let work = DispatchQueue(label: "frame.v2.catalog", qos: .userInitiated)
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var session = UUID().uuidString
    private var transport=StudioTransport()
    private let inference=DispatchQueue(label:"frame.v2.models",qos:.utility)

    init(root: URL, instance: URL, resources: URL) {
        self.instance = instance
        self.root = root
        self.resources = resources
    }

    enum Failure: Error { case offline, badReply }

    private func start() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let p = Process(), sender = Pipe(), receiver = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        let vars = ["STATE": root.path, "ORIGINAL":home+"/.frame-meta",
                    "DATABASE":home+"/Library/Application Support/FRAME", "P2P":home+"/.local/share/p2p-downloader",
                    "PREFS":home+"/Library/Preferences/com.xinfan.p2p-downloads.plist",
                    "SEED":home+"/.local/share/frame-v2-rehearsals",
                    "DESKTOP":home+"/Desktop", "DOWNLOADS":home+"/Downloads"]
        p.arguments = vars.flatMap { ["-D", $0.key+"="+$0.value] } +
            ["-f",resources.appendingPathComponent("runtime.sb").path, "/opt/homebrew/bin/python3","-IBS",
             resources.appendingPathComponent("host.py").path]
        p.currentDirectoryURL = root
        p.environment = ["PATH":"/opt/homebrew/bin:/usr/bin:/bin","LANG":"en_US.UTF-8",
                         "HOME":root.appendingPathComponent("home").path,
                         "TMPDIR":root.appendingPathComponent("tmp").path,
                         "FRAME_V2_LAB":root.path, "FRAME_V2_INSTANCE":instance.path]
        p.standardInput = sender
        p.standardOutput = receiver
        p.standardError = FileHandle.nullDevice
        try p.run()
        process = p
        input = sender.fileHandleForWriting
        output = receiver.fileHandleForReading
        session = UUID().uuidString
    }

    private func reset() {
        transport=StudioTransport()
        try? input?.close()
        try? output?.close()
        if process?.isRunning == true { process?.terminate() }
        input = nil; output = nil; process = nil
    }

    func stop() { work.async { self.reset() } }

    func submit(_ request: Data, reply: @escaping (Any?, String?) -> Void) {
        work.async { [self] in
            do {
                if self.process?.isRunning != true { self.reset(); try self.start() }
                guard let input = self.input, let output = self.output else { throw Failure.offline }
                var message = request
                if var body=try? JSONSerialization.jsonObject(with:request) as? [String:Any],
                   body["method"] as? String=="aiSetup" {
                    self.transport.prepare(&body)
                    message=try JSONSerialization.data(withJSONObject:body)
                }
                if var command=try? JSONSerialization.jsonObject(with:request) as? [String:Any],
                   command["method"] as? String=="poll",
                   (command["params"] as? [String:Any])?["session"] as? String != self.session {
                    command["method"]="snapshot"
                    message=try JSONSerialization.data(withJSONObject:command)
                }
                try input.write(contentsOf: message + Data([10]))
                var envelope=[String:Any]()
                while true {
                    var data = Data()
                    while data.last != 10 {
                        let part = output.availableData
                        guard !part.isEmpty, data.count + part.count < 48*1024*1024 else { throw Failure.badReply }
                        data.append(part)
                    }
                    guard let body = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {
                        throw Failure.badReply
                    }
                    if let job=body["schedule"] as? [String:Any], let ticket=job["ticket"] as? String {
                        // A slow model must never hold the only reader/writer connection.
                        let engine=self.transport,resources=self.resources
                        self.inference.async { [weak self] in
                            let result=engine.respond(job,resources:resources)
                            let message:[String:Any]=["method":"aiFinish","params":["ticket":ticket,"result":result]]
                            if let data=try? JSONSerialization.data(withJSONObject:message) {
                                self?.submit(data) {_,_ in }
                            }
                        }
                    }
                    if body["broker"] != nil {
                        let reply=self.transport.respond(body,resources:self.resources)
                        try input.write(contentsOf:JSONSerialization.data(withJSONObject:reply)+Data([10]))
                        continue
                    }
                    envelope=body
                    break
                }
                var result = envelope["result"]
                if var typed = result as? [String:Any], typed["revision"] != nil {
                    typed["session"] = self.session
                    result = typed
                }
                let response = result, error = envelope["error"] as? String
                if let body=try? JSONSerialization.jsonObject(with:message) as? [String:Any],
                   let method=body["method"] as? String,
                   (method=="aiSetup" && error != nil) || (method=="switchEngine" && error == nil) {
                    self.transport=StudioTransport()
                }
                DispatchQueue.main.async { reply(response, error) }
            } catch {
                self.reset()
                DispatchQueue.main.async { reply(nil, "离线资料服务无法连接") }
            }
        }
    }
}
