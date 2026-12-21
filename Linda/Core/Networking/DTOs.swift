import Foundation

struct SessionUser: Codable, Hashable, Sendable {
    var id: String
    var name: String
    var email: String
    var role: String
    var token: String?
    /// Profile fields (Settings › Account), for prompts' `{{USER_BIO}}` and the like; older servers leave them out.
    var bio: String?
    var gender: String?
    /// yyyy-MM-dd.
    var dateOfBirth: String?

    enum CodingKeys: String, CodingKey {
        case id, name, email, role, token, bio, gender
        case dateOfBirth = "date_of_birth"
    }
}

/// A second sign-in step Open WebUI asks for when the admin requires an authenticator (`next_step`).
struct MFAChallenge: Hashable, Sendable {
    enum Kind: String, Sendable { case enroll, verify, recover }
    var kind: Kind
    var token: String
}

/// What a sign-in answers with: a session, an authenticator step first, or an account still waiting
/// for an admin (0.14 answers `next_step: pending` instead of a session with the pending role).
enum SignInStep: Hashable, Sendable {
    case session(SessionUser)
    case challenge(MFAChallenge)
    case pending

    init(_ answer: JSONValue) throws {
        if answer["next_step"]?.string == "pending" { self = .pending; return }
        if let token = answer["challenge_token"]?.string {
            guard let kind = answer["next_step"]?.string.flatMap(MFAChallenge.Kind.init) else {
                throw APIError(status: 0, message: "This server asks for a sign-in step Linda doesn't know. Update Linda.")
            }
            self = .challenge(MFAChallenge(kind: kind, token: token))
            return
        }
        self = .session(try JSONDecoder().decode(SessionUser.self, from: JSONEncoder().encode(answer)))
    }
}

struct ServerConfig: Decodable, Sendable {
    var name: String?
    var version: String?
    var features: [String: JSONValue]?
    /// Speech settings the server exposes, such as `tts.voice` (its default voice).
    var audio: JSONValue?
    /// The admin's interface settings, such as `default_interface_settings`.
    var ui: JSONValue?
    /// Upload limits: `max_size` (MB) and `max_count`, either missing for no limit.
    var file: JSONValue?

    /// Single sign-on: `providers` maps each provider's id to its name (`{"oidc": "Okta"}`).
    var oauth: JSONValue?

    enum CodingKeys: String, CodingKey {
        case name, version, features, audio, ui, file, oauth
    }

    /// The single sign-on providers the sign-in page offers, by name.
    var ssoProviders: [(id: String, name: String)] {
        (oauth?["providers"]?.object ?? [:]).map { (id: $0.key, name: Self.providerName($0.key, $0.value.string)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The well-known providers by their own names, as the web app's buttons say; others by the admin's name.
    static func providerName(_ id: String, _ name: String?) -> String {
        switch id {
        case "google": "Google"
        case "microsoft": "Microsoft"
        case "github": "GitHub"
        case "feishu": "Feishu"
        default: (name?.isEmpty == false && name != id) ? name! : "SSO"
        }
    }

    /// Whether the sign-in page shows the email and password form (older servers don't say: they do).
    var loginFormEnabled: Bool { features?["enable_login_form"]?.bool ?? true }

    /// Why a file of `size` bytes can't be attached beside `attached` others, as the web app's MessageInput says
    /// it; nil when it can.
    func uploadRefusal(size: Int?, attached: Int) -> String? {
        if let count = file?["max_count"]?.double, Double(attached + 1) > count {
            return "You can only chat with a maximum of \(Int(count)) file(s) at a time."
        }
        if let mb = file?["max_size"]?.double, let size, Double(size) > mb * 1024 * 1024 {
            return "File size should not exceed \(mb.formatted()) MB."
        }
        return nil
    }

    func feature(_ key: String) -> Bool { features?[key]?.bool ?? false }
}

/// A plugin: a workspace tool, OpenAPI tool server or MCP server (GET /api/v1/tools/).
struct ToolItem: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var meta: JSONValue?
    var description: String { meta?["description"]?.string ?? "" }

    /// The icon Open WebUI 0.14.1's tools menu shows for it: `meta.profile_image_url` (a server path or a web
    /// or data: URL), else the tool's own `manifest.icon_url`; nil leaves the wrench.
    func iconURL(_ api: APIClient) -> URL? {
        api.iconURL(meta?["profile_image_url"]) ?? api.iconURL(meta?["manifest"]?["icon_url"])
    }
}

/// A prompt saved in Workspace › Prompts, offered as a slash command in the composer (GET /api/v1/prompts/).
struct PromptCommand: Identifiable, Hashable, Sendable {
    var id: String
    /// The command without its slash: `summarize` for /summarize.
    var command: String
    var name: String
    var content: String

    /// Read leniently, as versions differ: the command with or without its slash, `name` (newer) or
    /// `title` (older). Nil for an entry without a command or content, or one switched off (`is_active` false).
    nonisolated init?(json: JSONValue) {
        guard var command = json["command"]?.string?.trimmingCharacters(in: .whitespaces),
              let content = json["content"]?.string, json["is_active"]?.bool != false else { return nil }
        if command.hasPrefix("/") { command.removeFirst() }
        guard !command.isEmpty else { return nil }
        self.command = command
        self.content = content
        name = json["name"]?.string ?? json["title"]?.string ?? command
        id = json["id"]?.string ?? command
    }

    nonisolated init(id: String? = nil, command: String, name: String, content: String) {
        self.id = id ?? command
        self.command = command
        self.name = name
        self.content = content
    }

    /// Prompts from the list response: a bare array, or a page with `items`. Entries that don't read are skipped.
    nonisolated static func list(from json: JSONValue) -> [PromptCommand] {
        (json.array ?? json["items"]?.array ?? []).compactMap(PromptCommand.init(json:))
    }
}

/// A skill from Workspace › Skills (GET /api/v1/skills/): mentioned in a message with `$` (or picked
/// from the `/` list) or switched on for a chat from the composer's + menu. The list carries no content;
/// the server loads it for the messages that ask.
struct SkillItem: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var description: String

    /// Read leniently, like prompts: nil for an entry without an id, or one switched off (`is_active` false).
    /// The description may sit at the top level or in `meta`.
    nonisolated init?(json: JSONValue) {
        guard let id = json["id"]?.string?.trimmingCharacters(in: .whitespaces), !id.isEmpty,
              json["is_active"]?.bool != false else { return nil }
        self.id = id
        let name = json["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.name = name.isEmpty ? id : name
        description = (json["description"]?.string ?? json["meta"]?["description"]?.string ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated init(id: String, name: String, description: String = "") {
        self.id = id
        self.name = name
        self.description = description
    }

    /// Skills from the list response: a bare array, or a page with `items`. Entries that don't read are skipped.
    nonisolated static func list(from json: JSONValue) -> [SkillItem] {
        (json.array ?? json["items"]?.array ?? []).compactMap(SkillItem.init(json:))
    }
}

/// An Open Terminal machine the user can reach (GET /api/v1/machines/).
struct Machine: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    /// Set for a machine made from a template: an instance is started for the chat when it's first used.
    var templateId: String?
    /// `chat` or `model` for per-chat or per-model instances; nil for one shared machine.
    var scope: String?

    enum CodingKeys: String, CodingKey {
        case id, name, scope
        case templateId = "template_id"
    }

    nonisolated init(id: String, name: String, templateId: String? = nil, scope: String? = nil) {
        self.id = id
        self.name = name
        self.templateId = templateId
        self.scope = scope
    }

    /// One of the person's own paired devices (Open WebUI's Tether), listed apart from servers.
    /// Its id is `tether:<connection>`, or `tether:<connection>:<service>` for a terminal added in Tether.
    var isDevice: Bool { Self.isDevice(id) }
    static func isDevice(_ id: String) -> Bool { id.hasPrefix("tether:") }
    /// Started on demand, so there's nothing to check until a chat uses it.
    var startsOnDemand: Bool { templateId != nil }
    var displayName: String { name.isEmpty ? id : name }
}

/// Whether a machine answers, as the machine picker shows it.
enum MachineStatus: Equatable, Sendable {
    case checking, online, offline, onDemand
}

struct AIModel: Identifiable, Hashable, Sendable {
    /// Why a picture can't go to these models, as the web app's MessageInput says it: none of them can see.
    static func imageRefusal(_ models: [AIModel]) -> String? {
        !models.isEmpty && !models.contains(where: \.vision) ? "Selected model(s) do not support image inputs" : nil
    }

    var id: String
    var name: String
    var ownedBy: String?
    var description: String?
    /// Filters this model offers as per-chat switches (functions with `toggle`).
    var filters: [ModelFilter] = []
    /// Filters attached to this model in its settings (they run on every chat with it).
    var filterIds: [String] = []
    /// Switchable filters that start switched on in a new chat (model editor › Default filters).
    var defaultFilterIds: [String] = []
    /// Action buttons the model offers under its replies (functions of type action).
    var actions: [ModelAction] = []
    /// A Pipe function's model (or one model of a manifold), served by a function on the server.
    var isPipe = false
    /// Tools attached to this model in its settings; Open WebUI's web app turns them on for every chat with it.
    var toolIds: [String] = []
    /// Open WebUI's Vision capability (model editor › Capabilities); unset means on, as in Open WebUI.
    var vision = true
    /// Whether the model's info has any capabilities set at all (an unset Vision may still be a text-only model).
    var visionExplicit = false
    /// Built-in tool capabilities default to on when the model does not specify them.
    var webSearch = true
    var imageGeneration = true
    var codeInterpreter = true
    /// Reasoning efforts the model server says it accepts (`reasoning.supported_efforts`), lowest first.
    var efforts: [String] = []
    /// The model's context window in tokens, when the server or its Open WebUI settings say.
    var contextWindow: Int?

    /// Models served through a cloud bridge carry a provider prefix.
    var isCloudBridge: Bool {
        ["claude/", "copilot/", "gemini/"].contains { id.hasPrefix($0) }
    }

    /// The provider this model comes through, for grouping in the model picker.
    var provider: String {
        if id.hasPrefix("claude/") { return "Claude" }
        if id.hasPrefix("copilot/") { return "Copilot" }
        if id.hasPrefix("gemini/") { return "Antigravity" }
        if let slash = id.firstIndex(of: "/") { return String(id[..<slash]).capitalized }
        return "Local"
    }

    static let providerIcons = ["Local": "desktopcomputer", "Claude": "sparkle", "Copilot": "chevron.left.forwardslash.chevron.right",
                                "Antigravity": "atom"]

    /// The name without the provider prefix and the "(cloud)"/"(local)" tag, for rows inside a provider group.
    var shortName: String {
        var n = name
        for tag in [" (cloud)", " (local)"] where n.hasSuffix(tag) { n.removeLast(tag.count) }
        for prefix in [provider + " ", "Antigravity "] where n.hasPrefix(prefix) && n.count > prefix.count {
            n.removeFirst(prefix.count)
        }
        return n
    }
}

struct ModelFilter: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var description: String
    /// The filter's `icon` / `icon_url`: a web or data: URL.
    var icon: URL? = nil
    /// Whether the filter has settings each person can change (UserValves).
    var hasUserValves = false
}

/// A button under a reply that runs an Action function (`<function id>` or `<function id>.<sub id>`).
struct ModelAction: Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var description: String
    var icon: URL?

    /// The function that owns it, for its settings.
    var functionId: String { id.split(separator: ".", maxSplits: 1).first.map(String.init) ?? id }
}

struct ChatSummary: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var updatedAt: Int
    var createdAt: Int
    var archived: Bool?
    /// When the person last read the chat (seconds); nil or 0 when never, or marked unread.
    var lastReadAt: Int?
    /// The server is running a reply in it now.
    var active: Bool?
    /// A tool call in it waits for the person's approval.
    var pendingApproval: Bool?

    enum CodingKeys: String, CodingKey {
        case id, title, archived, active
        case updatedAt = "updated_at"
        case createdAt = "created_at"
        case lastReadAt = "last_read_at"
        case pendingApproval = "pending_approval"
    }

    init(id: String, title: String, updatedAt: Int, createdAt: Int, archived: Bool? = nil,
         lastReadAt: Int? = nil, active: Bool? = nil, pendingApproval: Bool? = nil) {
        self.id = id; self.title = title; self.updatedAt = updatedAt; self.createdAt = createdAt
        self.archived = archived; self.lastReadAt = lastReadAt; self.active = active; self.pendingApproval = pendingApproval
    }

    /// Open WebUI keeps seconds; some older rows hold nanoseconds.
    nonisolated static func seconds(_ stamp: Int) -> Int { stamp > 10_000_000_000 ? stamp / 1_000_000_000 : stamp }

    var updatedSeconds: Int { Self.seconds(updatedAt) }
    var createdSeconds: Int { Self.seconds(createdAt) }
    var updatedDate: Date { Date(timeIntervalSince1970: TimeInterval(updatedSeconds)) }
    var createdDate: Date { Date(timeIntervalSince1970: TimeInterval(createdSeconds)) }
}

/// A folder from Open WebUI's sidebar (`GET /api/v1/folders/`). Folders nest by `parentId`.
struct ChatFolder: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var parentId: String?
    /// Open in the sidebar; kept on the server, so the web app and Linda share it.
    var isExpanded: Bool
    /// Unread chats in it and in its subfolders.
    var unreadCount: Int
    var createdAt: Int
    var updatedAt: Int
    /// Who shared it, for a folder someone else shared with this person (`owner_name`); nil for their own.
    var ownerName: String?
    /// Whether this person may change it (`write_access`): their own folders, and shared ones they may write.
    /// Servers before shared folders don't send it, and every folder there is the person's own.
    var writeAccess: Bool
    /// The machine its chats run on (`machine_id`), when it has one: a new chat in it starts there.
    var machineId: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, name
        case machineId = "machine_id"
        case parentId = "parent_id"
        case isExpanded = "is_expanded"
        case unreadCount = "unread_count"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case ownerName = "owner_name"
        case writeAccess = "write_access"
    }

    init(id: String, name: String, parentId: String? = nil, isExpanded: Bool = false, unreadCount: Int = 0,
         createdAt: Int = 0, updatedAt: Int = 0, ownerName: String? = nil, writeAccess: Bool = true) {
        self.id = id; self.name = name; self.parentId = parentId; self.isExpanded = isExpanded
        self.unreadCount = unreadCount; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.ownerName = ownerName; self.writeAccess = writeAccess
    }

    /// Shared with this person by someone else.
    var isShared: Bool { ownerName != nil }
    /// Its icon wherever a folder is shown: a person beside the folder for one shared with this person.
    var symbol: String { isShared ? "folder.and.person" : "folder" }

    /// What the folder's menu offers, as Open WebUI's FolderMenu: a shared folder this person may only read
    /// keeps Mark All as Read and loses New Subfolder, Rename and Delete.
    enum Action: Hashable, CaseIterable { case newSubfolder, rename, markRead, delete }
    var actions: [Action] {
        isShared && !writeAccess ? [.markRead] : Action.allCases
    }
    /// Whether chats can be moved into it (as the web app: moving inside needs write access).
    var takesChats: Bool { !isShared || writeAccess }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        parentId = try c.decodeIfPresent(String.self, forKey: .parentId)
        isExpanded = try c.decodeIfPresent(Bool.self, forKey: .isExpanded) ?? false
        unreadCount = try c.decodeIfPresent(Int.self, forKey: .unreadCount) ?? 0
        createdAt = try c.decodeIfPresent(Int.self, forKey: .createdAt) ?? 0
        updatedAt = try c.decodeIfPresent(Int.self, forKey: .updatedAt) ?? 0
        ownerName = try c.decodeIfPresent(String.self, forKey: .ownerName)
        writeAccess = try c.decodeIfPresent(Bool.self, forKey: .writeAccess) ?? true
        machineId = try c.decodeIfPresent(String.self, forKey: .machineId)
    }
}

struct ChatRecord: Decodable, Sendable {
    var id: String
    var title: String
    var chat: JSONValue
    var pinned: Bool?
    var archived: Bool
    var runIds: [String]?
    /// For replies still streaming when the chat was read: the number of the last event its copy includes.
    var streamSequences: [String: Int]? = nil

    enum CodingKeys: String, CodingKey {
        case id, title, chat, pinned, archived
        case runIds = "run_ids"
        case streamSequences = "stream_sequences"
    }
}

nonisolated struct KnowledgeBase: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var description: String
    var updatedAt: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, description
        case updatedAt = "updated_at"
    }
}

struct UploadedFile: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var filename: String
    var meta: JSONValue?
    var data: JSONValue?
    var updatedAt: Int?

    enum CodingKeys: String, CodingKey {
        case id, filename, meta, data
        case updatedAt = "updated_at"
    }

    var name: String { meta?["name"]?.string ?? filename }

    var size: Int? { meta?["size"]?.int }
    var contentType: String? { meta?["content_type"]?.string }
    var status: String? { data?["status"]?.string }
}

/// Either a page-style `{items: [...]}` response or a bare array.
struct ItemsOrArray<T: Decodable>: Decodable {
    var items: [T]

    init(from decoder: Decoder) throws {
        if let array = try? [T](from: decoder) {
            items = array
        } else {
            items = try ItemsWrapper<T>(from: decoder).items
        }
    }
}

struct ItemsWrapper<T: Decodable>: Decodable {
    var items: [T]
}
