#if PLAYERQA
import AppKit
import Foundation
import P2PCore

/// In-process Google API transport for the signed QA target. No account is consulted.
final class DriveFixture: URLProtocol {
    override class func canInit(with request:URLRequest)->Bool {true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func stopLoading(){}
    override func startLoading(){
        guard let url=request.url,let client else{return}
        do{
            guard request.value(forHTTPHeaderField:"Authorization")=="Bearer fixture" else{throw URLError(.userAuthenticationRequired)}
            let body:Data,mime:String
            if url.host=="www.googleapis.com" && url.path=="/drive/v3/files" {
                let offset=url.query?.contains("pageToken=page2")==true ? 3:0
                let labels=["海边的日落","沙漠旅行","山海之间","山谷的晨光","晚霞","湖畔"]
                var rows=[[String:Any]]()
                for index in (1+offset)...(3+offset){
                    rows.append(["id":"qa\(index)","name":labels[index-1]+".mp4","mimeType":"video/mp4",
                        "size":"1000","hasThumbnail":true,"version":"v1","thumbnailLink":"https://drive.google.com/thumb/\(index)"])
                }
                rows.append(["id":"ignored","name":"ignored.txt","mimeType":"text/plain"])
                var data:[String:Any]=["files":rows]
                if offset==0 {data["nextPageToken"]="page2"}
                body=try JSONSerialization.data(withJSONObject:data);mime="application/json"
            }else if url.host=="drive.google.com",let n=Int(url.lastPathComponent),(1...6).contains(n){
                body=try Data(contentsOf:Bundle.main.resourceURL!.appendingPathComponent("Samples/\(n).jpg"))
                mime="image/jpeg"
            }else{throw URLError(.badURL)}
            let reply=HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",headerFields:["Content-Type":mime])!
            client.urlProtocol(self,didReceive:reply,cacheStoragePolicy:.notAllowed)
            client.urlProtocol(self,didLoad:body)
            client.urlProtocolDidFinishLoading(self)
        }catch{client.urlProtocol(self,didFailWithError:error)}
    }
}
#endif
