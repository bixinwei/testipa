import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Foundation
import Security
import CryptoKit

private let cmdPrefix = "LCBRIDGE/1 COMMAND\n"
private let resultPrefix = "LCBRIDGE/1 RESULT\n"
private let limit = 40 * 1024
private func fail(_ s: String) -> NSError { NSError(domain: "Bridge", code: 1, userInfo: [NSLocalizedDescriptionKey:s]) }

struct Command: Codable, Identifiable {
    let session: String
    let id: String
    let op: String
    let path: String
    let offset: Int?
    let length: Int?
    let data: String?
    let sha256: String?
}
struct Comment: Decodable {
    struct User: Decodable { let login: String }
    let id: Int64
    let body: String
    let user: User
}
struct RepoInfo: Decodable { let `private`: Bool }
struct UserInfo: Decodable { let login: String }
struct IssueInfo: Decodable { let state: String }

enum KeyStore {
    static let base: [String:Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"LCFileBridge",kSecAttrAccount as String:"github"]
    static func get() -> String {
        var q = base; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &value) == errSecSuccess, let d = value as? Data else { return "" }
        return String(data:d,encoding:.utf8) ?? ""
    }
    static func set(_ token: String) throws {
        SecItemDelete(base as CFDictionary)
        if token.isEmpty { return }
        var q = base; q[kSecValueData as String] = Data(token.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(q as CFDictionary,nil) == errSecSuccess else { throw fail("无法储存令牌") }
    }
}
final class GitHub {
    let token: String
    let repo: String
    let issue: Int
    var owner: String { String(repo.split(separator:"/").first ?? "").lowercased() }
    private let client: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 25; c.timeoutIntervalForResource = 45
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration:c)
    }()
    init(_ token: String, repo: String, issue: Int) { self.token = token; self.repo = repo; self.issue = issue }
    func call<T:Decodable>(_ path: String, body: [String:String]? = nil) async throws -> T {
        guard let u = URL(string:"https://api.github.com"+path) else { throw fail("请求地址无效") }
        var r = URLRequest(url:u); r.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        r.setValue("application/vnd.github+json",forHTTPHeaderField:"Accept")
        r.setValue("2022-11-28",forHTTPHeaderField:"X-GitHub-Api-Version")
        r.setValue("LCFileBridge/1.0",forHTTPHeaderField:"User-Agent")
        if let body = body { r.httpMethod = "POST"; r.setValue("application/json",forHTTPHeaderField:"Content-Type"); r.httpBody = try JSONEncoder().encode(body) }
        let (d,res) = try await client.data(for:r)
        guard let h = res as? HTTPURLResponse, (200...299).contains(h.statusCode) else {
            throw fail("GitHub HTTP "+String((res as? HTTPURLResponse)?.statusCode ?? 0)+"；检查令牌权限或网络")
        }
        return try JSONDecoder().decode(T.self,from:d)
    }
    func verify() async throws {
        let u: UserInfo = try await call("/user")
        guard u.login.lowercased() == owner else { throw fail("必须使用授权仓库所有者的令牌") }
        let r: RepoInfo = try await call("/repos/"+repo)
        guard r.private else { throw fail("仓库不再是私有，拒绝传输") }
        let i: IssueInfo = try await call("/repos/"+repo+"/issues/"+String(issue))
        guard i.state == "open" else { throw fail("通信 Issue 已关闭") }
    }
    func post(_ body: String) async throws {
        guard body.utf8.count <= 64000 else { throw fail("响应太大") }
        let _: Comment = try await call("/repos/"+repo+"/issues/"+String(issue)+"/comments",body:["body":body])
    }
    func comments(since: String, page: Int) async throws -> [Comment] {
        try await call("/repos/"+repo+"/issues/"+String(issue)+"/comments?per_page=100&page="+String(page)+"&since="+since)
    }
}

struct FileEntry: Codable {
    let name: String
    let directory: Bool
    let size: Int?
    let symlink: Bool
}
final class LocalFiles {
    let root: URL
    init(_ root: URL) { self.root = root }
    func target(_ path: String, allowMissing: Bool = false) throws -> URL {
        if path.isEmpty { return root }
        guard path.utf8.count <= 1024, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { throw fail("路径无效") }
        let pieces = path.split(separator:"/",omittingEmptySubsequences:false).map(String.init)
        guard pieces.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }) else { throw fail("禁止越出授权目录") }
        var url = root
        for (index,part) in pieces.enumerated() {
            url = url.appendingPathComponent(part)
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath:url.path)
                guard attrs[.type] as? FileAttributeType != .typeSymbolicLink else { throw fail("禁止符号链接") }
                if index < pieces.count-1 && attrs[.type] as? FileAttributeType != .typeDirectory { throw fail("上级不是目录") }
            } catch {
                if allowMissing && index == pieces.count-1,
                   (error as NSError).domain == NSCocoaErrorDomain,
                   [NSFileNoSuchFileError,NSFileReadNoSuchFileError].contains((error as NSError).code) { break }
                throw error
            }
        }
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(base+"/") else { throw fail("路径越界") }
        return url
    }
    func coordinated<T>(_ url: URL, write: Bool = false, body: (URL)throws->T) throws -> T {
        var error: NSError?
        var output: Result<T,Error>?
        let c = NSFileCoordinator(filePresenter:nil)
        if write {
            c.coordinate(writingItemAt:url,options:.forReplacing,error:&error) { u in output = Result { try body(u) } }
        } else {
            c.coordinate(readingItemAt:url,options:[],error:&error) { u in output = Result { try body(u) } }
        }
        if let error = error { throw error }
        guard let result = output else { throw fail("文件协调失败") }
        return try result.get()
    }
    func digest(_ d: Data) -> String { SHA256.hash(data:d).map{String(format:"%02x",$0)}.joined() }
    func execute(_ c: Command, approved: Bool = false) throws -> [String:Any] {
        guard root.startAccessingSecurityScopedResource() else { throw fail("系统目录授权已失效，请重新选择") }
        defer { root.stopAccessingSecurityScopedResource() }
        let fm = FileManager.default
        switch c.op {
        case "list":
            let u = try target(c.path)
            return try coordinated(u) { dir in
                let items = try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:[.isDirectoryKey,.fileSizeKey,.isSymbolicLinkKey],options:[]).sorted{$0.lastPathComponent < $1.lastPathComponent}
                let offset = c.offset ?? 0
                guard offset >= 0, offset <= items.count else { throw fail("分页越界") }
                let end = min(items.count,offset+20)
                let entries = try items[offset..<end].map { u -> FileEntry in
                    let v = try u.resourceValues(forKeys:[.isDirectoryKey,.fileSizeKey,.isSymbolicLinkKey])
                    return FileEntry(name:u.lastPathComponent,directory:v.isDirectory ?? false,size:v.fileSize,symlink:v.isSymbolicLink ?? false)
                }
                let arr = try JSONSerialization.jsonObject(with:JSONEncoder().encode(entries))
                return ["entries":arr,"total":items.count,"next":end,"eof":end == items.count]
            }
        case "read":
            guard !c.path.isEmpty else { throw fail("必须指定文件") }
            let u = try target(c.path)
            let offset = c.offset ?? 0, length = c.length ?? limit
            guard offset >= 0, length > 0, length <= limit else { throw fail("无效读取范围") }
            return try coordinated(u) { file in
                let a = try fm.attributesOfItem(atPath:file.path)
                guard a[.type] as? FileAttributeType == .typeRegular, let size = a[.size] as? NSNumber, offset <= size.intValue else { throw fail("不是普通文件或偏移越界") }
                let h = try FileHandle(forReadingFrom:file); defer { try? h.close() }
                try h.seek(toOffset:UInt64(offset))
                let d = try h.read(upToCount:length) ?? Data()
                return ["data":d.base64EncodedString(),"offset":offset,"size":size.intValue,"next":offset+d.count,"eof":offset+d.count >= size.intValue,"sha256":digest(d)]
            }
        case "write":
            guard approved else { throw fail("用户尚未批准写入") }
            guard !c.path.isEmpty, let b = c.data, b.utf8.count <= 56000, let d = Data(base64Encoded:b), d.count <= limit else { throw fail("写入文件须小于等于 40 KiB") }
            let u = try target(c.path,allowMissing:true)
            return try coordinated(u,write:true) { file in
                let exists = fm.fileExists(atPath:file.path)
                if exists {
                    let a = try fm.attributesOfItem(atPath:file.path)
                    guard a[.type] as? FileAttributeType == .typeRegular, let n = a[.size] as? NSNumber, n.intValue <= limit else { throw fail("拒绝覆盖非普通文件或大文件") }
                    let old = try Data(contentsOf:file)
                    guard c.sha256 == digest(old) else { throw fail("原文件校验不匹配，先重新读取") }
                    // Retain original in app-private Documents; no extra data leaves the device.
                    let backups = fm.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("BridgeBackups",isDirectory:true)
                    try fm.createDirectory(at:backups,withIntermediateDirectories:true)
                    try old.write(to:backups.appendingPathComponent(UUID().uuidString+"-"+file.lastPathComponent),options:.atomic)
                } else if c.sha256 != nil { throw fail("预期原文件不存在") }
                try d.write(to:file,options:.atomic)
                return ["size":d.count,"sha256":digest(d),"replaced":exists]
            }
        default: throw fail("不支持该操作")
        }
    }
}

@MainActor final class BridgeModel: ObservableObject {
    @Published var token = KeyStore.get()
    @Published var repository = UserDefaults.standard.string(forKey:"repository") ?? ""
    @Published var issueText = UserDefaults.standard.string(forKey:"issue") ?? ""
    @Published var root: URL?
    @Published var status = "未连接"
    @Published var running = false
    @Published var session = ""
    @Published var pending: Command?
    @Published var log: [String] = []
    private var worker: Task<Void,Never>?
    private var continuation: CheckedContinuation<Bool,Never>?
    init() {
        if let d = UserDefaults.standard.data(forKey:"rootBookmark") {
            var stale = false
            if let u = try? URL(resolvingBookmarkData:d,options:[],relativeTo:nil,bookmarkDataIsStale:&stale), !stale { root = u }
        }
    }
    func choose(_ url: URL) {
        guard !running else { return }
        guard url.startAccessingSecurityScopedResource() else { status = "目录授权失败"; return }
        defer { url.stopAccessingSecurityScopedResource() }
        root = url
        if let data = try? url.bookmarkData(options:.minimalBookmark,includingResourceValuesForKeys:nil,relativeTo:nil) { UserDefaults.standard.set(data,forKey:"rootBookmark") }
        status = "目录已授权"
    }
    func clear() { guard !running else { return }; try? KeyStore.set(""); token = ""; root = nil; UserDefaults.standard.removeObject(forKey:"rootBookmark"); status = "已清除连接配置" }
    func record(_ s:String) { log.insert(s,at:0); if log.count > 30 { log.removeLast() } }
    func approve(_ value: Bool) { let c = continuation; continuation = nil; pending = nil; c?.resume(returning:value) }
    func stop() { worker?.cancel(); approve(false); running = false; session = ""; status = "已断开" }
    func start() {
        guard !running, let root = root, !token.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
        let t = token.trimmingCharacters(in:.whitespacesAndNewlines)
        do { try KeyStore.set(t) } catch { status = error.localizedDescription; return }
        let r = repository.trimmingCharacters(in:.whitespacesAndNewlines)
        guard r.range(of:"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$",options:.regularExpression) != nil, let issue = Int(issueText), issue > 0 else { status = "请输入有效的私有仓库和 Issue 编号"; return }
        UserDefaults.standard.set(r,forKey:"repository"); UserDefaults.standard.set(issueText,forKey:"issue")
        let gh = GitHub(t,repo:r,issue:issue), files = LocalFiles(root), sid = UUID().uuidString
        let since = ISO8601DateFormatter().string(from:Date().addingTimeInterval(-10))
        session = sid; running = true; status = "连接中…"
        worker = Task {
            do {
                try await gh.verify()
                try Task.checkCancellation()
                try await gh.post("LCBRIDGE/1 READY\n"+sid)
                try Task.checkCancellation()
                status = "已连接 · 请保持此应用在前台"
                var seen = Set<String>()
                while !Task.isCancelled {
                    do {
                        try await gh.verify()
                        var page = 1
                        while page <= 30 {
                            let comments = try await gh.comments(since:since,page:page)
                            for comment in comments {
                                try Task.checkCancellation()
                                guard comment.user.login.lowercased() == gh.owner, comment.body.hasPrefix(cmdPrefix),
                                      let data = String(comment.body.dropFirst(cmdPrefix.count)).data(using:.utf8),
                                      let c = try? JSONDecoder().decode(Command.self,from:data),
                                      c.session == sid, UUID(uuidString:c.id) != nil, !seen.contains(c.id) else { continue }
                                var response: [String:Any] = ["id":c.id,"session":sid]
                                do {
                                    var allowed = false
                                    if c.op == "write" {
                                        allowed = await withCheckedContinuation { cont in continuation = cont; pending = c }
                                    }
                                    try Task.checkCancellation()
                                    let result = try files.execute(c,approved:allowed)
                                    response["ok"] = true; response["result"] = result
                                } catch { response["ok"] = false; response["error"] = error.localizedDescription }
                                try Task.checkCancellation()
                                let d = try JSONSerialization.data(withJSONObject:response,options:[.sortedKeys,.withoutEscapingSlashes])
                                let body = resultPrefix+String(decoding:d,as:UTF8.self)
                                // Mark before network send: failed transmission must not repeat a write.
                                seen.insert(c.id)
                                var delivered = false
                                for _ in 0..<3 {
                                    do { try Task.checkCancellation(); try await gh.post(body); delivered = true; break }
                                    catch { try await Task.sleep(nanoseconds:3_000_000_000) }
                                }
                                record((response["ok"] as? Bool == true ? "成功 " : "失败 ")+c.op+" "+c.path+(delivered ? "" : "（响应发送失败）"))
                            }
                            if comments.count < 100 { break }; page += 1
                        }
                        status = "已连接 · 请保持此应用在前台"
                    } catch {
                        if Task.isCancelled { break }
                        status = "连接暂停："+error.localizedDescription
                    }
                    try await Task.sleep(nanoseconds:8_000_000_000)
                }
            } catch { if !Task.isCancelled { status = error.localizedDescription } }
            if session == sid { running = false; session = "" }
        }
    }
}

struct FolderPicker: UIViewControllerRepresentable {
    let onPick: (URL)->Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick) }
    func makeUIViewController(context:Context) -> UIDocumentPickerViewController {
        let p = UIDocumentPickerViewController(forOpeningContentTypes:[.folder],asCopy:false)
        p.delegate = context.coordinator; return p
    }
    func updateUIViewController(_ uiViewController:UIDocumentPickerViewController,context:Context) {}
    class Coordinator: NSObject,UIDocumentPickerDelegate {
        let onPick:(URL)->Void
        init(_ f:@escaping(URL)->Void) { onPick=f }
        func documentPicker(_ controller:UIDocumentPickerViewController,didPickDocumentsAt urls:[URL]) { if let url = urls.first { onPick(url) } }
    }
}
struct BridgeView: View {
    @StateObject private var m = BridgeModel()
    @State private var picker = false
    @Environment(\.scenePhase) private var phase
    var body: some View {
        NavigationView {
            Form {
                Section("授权目录") {
                    Text(m.root?.lastPathComponent ?? "未选择").font(.headline)
                    Button("选择文件夹") { picker = true }.disabled(m.running)
                    Text("请选择 我的 iPad / LiveContainer / Data / Application。仅允许访问所选目录。").font(.footnote).foregroundColor(.secondary)
                }
                Section("私有通信") {
                    TextField("仓库 owner/name",text:$m.repository).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(m.running)
                    TextField("Issue 编号",text:$m.issueText).keyboardType(.numberPad).disabled(m.running)
                    SecureField("GitHub Fine-grained token",text:$m.token).textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never).disabled(m.running)
                    Text("只需要该私有仓库的 Issues 读写权限。令牌仅存在本机钥匙串。文件内容将保留在私有 Issue 记录中。").font(.footnote).foregroundColor(.secondary)
                    Link("创建 GitHub 访问令牌",destination:URL(string:"https://github.com/settings/personal-access-tokens/new")!)
                }
                Section("连接") {
                    Text(m.status)
                    if m.running {
                        Text(m.session).font(.caption.monospaced()).textSelection(.enabled)
                        Button("断开连接",role:.destructive) { m.stop() }
                    } else {
                        Button("授权并开始连接（允许读取）") { m.start() }.disabled(m.root == nil || m.token.isEmpty || m.repository.isEmpty || m.issueText.isEmpty)
                        Button("清除本机授权和令牌",role:.destructive) { m.clear() }
                    }
                    Text("仅前台运行；切换应用即断开。修改文件需在此确认。").font(.footnote).foregroundColor(.secondary)
                }
                Section("操作记录") { ForEach(Array(m.log.enumerated()),id:\.offset) { item in Text(item.element).font(.footnote) } }
            }.navigationTitle("LC 文件桥接")
        }.navigationViewStyle(.stack)
        .sheet(isPresented:$picker) { FolderPicker { u in m.choose(u); picker = false } }
        .alert("允许修改文件？",isPresented:Binding(get:{m.pending != nil},set:{ if !$0 && m.pending != nil { m.approve(false) } })) {
            Button("拒绝",role:.cancel) { m.approve(false) }
            Button("确认写入",role:.destructive) { m.approve(true) }
        } message: { Text(m.pending?.path ?? "") }
        .onChange(of:phase) { p in if p == .background && m.running { m.stop() } }
    }
}
@main struct LCFileBridgeApp: App { var body: some Scene { WindowGroup { BridgeView() } } }
