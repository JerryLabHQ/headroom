import Foundation

public struct ToolListing: Sendable {
    public var items: [CleanItem] = []
    public var unseen: [Unseen] = []
    /// Folders on disk that belong to an item in `items`, so their size can be filled in from the scan.
    var folders: [String: String] = [:]
    public init() {}
}

/// Lists and deletes Docker images, volumes and build cache through the docker command.
public struct DockerTool: Sendable {
    let tool: ExternalTool
    /// Runs whatever is at `path`, unchecked. For tests; the app uses `find`.
    public init(unchecked path: String) { tool = ExternalTool(path: path, requirement: nil) }
    init(tool: ExternalTool) { self.tool = tool }

    private static let signedBy = ExternalTool.team("9BNSXJN65R")  // Docker Inc
    public static func isTrusted(at path: String) -> Bool { ExternalTool(path: SafetyPolicy.resolve(path), requirement: signedBy).isTrusted }

    /// The first docker command that Docker Inc signed.
    static func find(home: String) -> DockerTool? {
        let found = ["/Applications/Docker.app/Contents/Resources/bin/docker", "/usr/local/bin/docker", home + "/.docker/bin/docker",
                     "/opt/homebrew/bin/docker"]
            .filter { FileManager.default.isExecutableFile(atPath: $0) }
            .map { ExternalTool(path: SafetyPolicy.resolve($0), requirement: signedBy, environment: isolated(home: home)) }
        return (found.first(where: \.isTrusted) ?? found.first).map(DockerTool.init(tool:))
    }

    /// Docker loads plugins from, and connects to wherever is set in, a folder any program can write to. This gives
    /// it an empty one, so it runs only its own code and only ever reaches the Docker on this Mac.
    public static func isolated(home: String) -> [String: String] {
        let sockets = [home + "/.docker/run/docker.sock", "/var/run/docker.sock"]
        let socket = sockets.first { FileManager.default.fileExists(atPath: $0) } ?? sockets[0]
        // /var/empty belongs to macOS and nothing can be put in it.
        return ["DOCKER_CONFIG": "/var/empty", "DOCKER_HOST": "unix://" + socket, "DOCKER_BUILDKIT": "0"]
    }

    private struct Usage: Decodable {
        struct Image: Decodable { var Repository: String; var Tag: String; var ID: String; var Size: String; var UniqueSize: String?; var Containers: String?; var CreatedAt: String? }
        struct Volume: Decodable { var Name: String; var Size: String; var Links: String? }
        struct Cache: Decodable { var Size: String; var InUse: String?; var Shared: String? }
        struct Container: Decodable {
            var Names: String; var Image: String; var Mounts: String?; var State: String?
            var isStopped: Bool { State.map { ["exited", "created", "dead"].contains($0) } ?? false }
            var description: String { (isStopped ? "the stopped container " : "container ") + Names }
        }
        var Images: [Image]?
        var Volumes: [Volume]?
        var BuildCache: [Cache]?
        var Containers: [Container]?
    }

    public func list() -> ToolListing {
        var listing = ToolListing()
        guard tool.isTrusted else {
            listing.unseen.append(Unseen(place: "Docker", path: nil, reason: .toolUnavailable,
                                         detail: "The docker command on this Mac isn't signed by Docker, so Headroom won't run it."))
            return listing
        }
        guard let run = tool.run(["system", "df", "-v", "--format", "{{json .}}"], timeout: 40), run.status == 0,
              let usage = try? JSONDecoder().decode(Usage.self, from: Data(run.output.utf8)) else {
            listing.unseen.append(Unseen(place: "Docker", path: nil, reason: .toolUnavailable,
                                         detail: "Docker isn't running, so its images and volumes can't be listed. Start Docker, then scan again."))
            return listing
        }
        let docker = Owner("Docker", .tool)

        // An image can carry several names. Docker only lets go of it once every name is removed.
        var byID: [String: [Usage.Image]] = [:]
        for image in usage.Images ?? [] { byID[image.ID, default: []].append(image) }
        for (id, images) in byID {
            let first = images[0]
            let names = images.filter { $0.Repository != "<none>" && $0.Tag != "<none>" }.map { "\($0.Repository):\($0.Tag)" }
            let references = names.isEmpty ? [id] : names
            guard references.allSatisfy(Self.isSafe) else { continue }
            let digests = tool.run(["image", "inspect", "--format", "{{len .RepoDigests}}", "--", id], timeout: 15)
            let canDownload = digests?.status == 0 && (Int(digests!.output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0
            let users = (usage.Containers ?? []).filter { c in names.contains(c.Image) || names.contains(c.Image + ":latest") || id.contains(c.Image) }
            // A running container matters more than a stopped one.
            let inUse = (users.first { !$0.isStopped } ?? users.first)?.description ?? ((Int(first.Containers ?? "") ?? 0) > 0 ? "a container" : nil)
            listing.items.append(CleanItem(
                id: "docker-image:" + id, category: .docker, name: names.first ?? "Untagged image \(id.replacingOccurrences(of: "sha256:", with: "").prefix(12))",
                path: nil, what: names.count > 1 ? "A Docker image with \(names.count) names: \(names.joined(separator: ", "))." : "A Docker image.",
                owner: docker, lastUsed: LastUsed(first.CreatedAt.flatMap(Self.date), .notRecorded),
                consequence: canDownload ? .download : .gone,
                consequenceDetail: canDownload ? "Docker downloads it again when you next need it, if it's still published."
                    : "It was built on this Mac, so you'd need its Dockerfile to make it again.",
                onDisk: Self.bytes(first.Size), frees: Self.bytes(first.UniqueSize ?? first.Size),
                removal: .tool(.dockerImage(references: references)), inUseBy: inUse,
                note: !users.isEmpty && users.allSatisfy(\.isStopped) ? "Docker keeps an image for as long as a container was made from it, even a stopped one. If you don't need the container, remove it in Docker, then scan again." : nil))
        }
        for volume in usage.Volumes ?? [] where Self.isSafe(volume.Name) {
            let linked = (Int(volume.Links ?? "") ?? 0) > 0
            let user = (usage.Containers ?? []).first { ($0.Mounts ?? "").split(separator: ",").contains { $0 == volume.Name || (volume.Name.hasPrefix($0.replacingOccurrences(of: "…", with: "")) && $0.hasSuffix("…")) } }
            let size = Self.bytes(volume.Size)
            listing.items.append(CleanItem(
                id: "docker-volume:" + volume.Name, category: .docker, name: "Volume \(volume.Name)", path: nil,
                what: "Storage that containers write to. It can hold a real database.", owner: docker,
                lastUsed: LastUsed(nil, .notRecorded), consequence: .gone,
                consequenceDetail: "Everything stored in the volume is lost, including any database.", onDisk: size, frees: size,
                removal: .tool(.dockerVolume(volume.Name)), inUseBy: user?.description ?? (linked ? "a container" : nil)))
        }
        // Steps shared with an image stay until the image goes, so they don't count.
        let cache = (usage.BuildCache ?? []).filter { $0.InUse != "true" && $0.Shared != "true" }.reduce(Int64(0)) { $0 + Self.bytes($1.Size) }
        if cache > 0 {
            listing.items.append(CleanItem(
                id: "docker-build-cache", category: .docker, name: "Build cache", path: nil,
                what: "Steps Docker saved from earlier image builds.", owner: docker, lastUsed: LastUsed(nil, .notRecorded),
                consequence: .rebuilt, consequenceDetail: "Docker saves the steps again as you build. The next build will be slower.",
                onDisk: cache, frees: cache, removal: .tool(.dockerBuildCache)))
        }
        return listing
    }

    /// Names go on a command line, so anything that could be read as an option is refused.
    static func isSafe(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_.:/@-".unicodeScalars.contains($0)) }
    }

    /// "1.24GB" as docker prints it.
    static func bytes(_ text: String) -> Int64 {
        let number = text.prefix { $0.isNumber || $0 == "." }
        let unit = text.dropFirst(number.count).trimmingCharacters(in: .whitespaces).prefix(2).lowercased()
        let scale: Double = switch unit { case "kb": 1e3; case "mb": 1e6; case "gb": 1e9; case "tb": 1e12; default: 1 }
        return Int64((Double(number) ?? 0) * scale)
    }
    static func date(_ text: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return f.date(from: text.split(separator: " ").prefix(3).joined(separator: " "))
    }
}

/// Lists and deletes simulated iPhones and iPads through Xcode's simctl.
public struct SimulatorTool: Sendable {
    let tool: ExternalTool
    public init(unchecked path: String) { tool = ExternalTool(path: path, requirement: nil) }
    init(tool: ExternalTool) { self.tool = tool }

    /// simctl only comes with the full Xcode, not the Command Line Tools.
    static func find() -> SimulatorTool? {
        guard let developer = Shell.run("/usr/bin/xcode-select", ["-p"], timeout: 5), developer.status == 0 else { return nil }
        let path = developer.output.trimmingCharacters(in: .whitespacesAndNewlines) + "/usr/bin/simctl"
        let tool = ExternalTool(path: SafetyPolicy.resolve(path), requirement: "anchor apple")
        return FileManager.default.isExecutableFile(atPath: path) && tool.isTrusted ? SimulatorTool(tool: tool) : nil
    }

    private struct Listing: Decodable {
        struct Device: Decodable { var udid: String; var name: String; var state: String; var isAvailable: Bool?; var dataPath: String?; var dataPathSize: Int64?; var lastBootedAt: String? }
        struct Runtime: Decodable { var identifier: String; var name: String }
        var devices: [String: [Device]]
        var runtimes: [Runtime]?
    }

    public func list() -> ToolListing {
        var listing = ToolListing()
        guard let run = tool.run(["list", "-j", "devices", "runtimes"], timeout: 40), run.status == 0,
              let found = try? JSONDecoder().decode(Listing.self, from: Data(run.output.utf8)) else {
            listing.unseen.append(Unseen(place: "Simulators", path: nil, reason: .toolUnavailable, detail: "Xcode didn't return its list of simulators."))
            return listing
        }
        let names = Dictionary((found.runtimes ?? []).map { ($0.identifier, $0.name) }, uniquingKeysWith: { a, _ in a })
        for (runtime, devices) in found.devices {
            let system = names[runtime] ?? runtime.replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: "").replacingOccurrences(of: "-", with: " ")
            for device in devices where UUID(uuidString: device.udid) != nil {
                let id = "simulator:" + device.udid
                let missing = device.isAvailable == false
                let size = device.dataPathSize ?? 0
                listing.items.append(CleanItem(
                    id: id, category: .xcode, name: "\(device.name), \(system)", path: nil,
                    what: missing ? "A simulated device for a system version that's no longer installed. It can't be started."
                                  : "A simulated device, with the apps and data on it.",
                    owner: Owner("Xcode", .app, bundleID: "com.apple.dt.xcode"),
                    lastUsed: LastUsed(device.lastBootedAt.flatMap { ISO8601DateFormatter().date(from: $0) }, device.lastBootedAt == nil ? .notRecorded : .opened),
                    consequence: .gone, consequenceDetail: "You can add a new simulator in Xcode, but the apps and data on this one are lost.",
                    onDisk: size, frees: size, removal: .tool(.simulatorDevice(device.udid)),
                    inUseBy: device.state == "Shutdown" ? nil : "Simulator"))
                if let data = device.dataPath { listing.folders[(data as NSString).deletingLastPathComponent] = id }
            }
        }
        return listing
    }
}

/// Runs the deletions that only a tool can do.
struct ToolRunner: Sendable {
    var docker: DockerTool?
    var simulators: SimulatorTool?

    /// The exact command. Nothing is ever forced, so Docker itself refuses anything a container still uses.
    func command(for action: ToolCommand) -> (tool: ExternalTool, arguments: [String])? {
        switch action {
        case .dockerImage(let references):
            guard let docker, references.allSatisfy(DockerTool.isSafe) else { return nil }
            return (docker.tool, ["image", "rm", "--"] + references)
        case .dockerVolume(let name):
            guard let docker, DockerTool.isSafe(name) else { return nil }
            return (docker.tool, ["volume", "rm", "--", name])
        case .dockerBuildCache:
            guard let docker else { return nil }
            return (docker.tool, ["builder", "prune", "--force"])
        case .simulatorDevice(let udid):
            guard let simulators, UUID(uuidString: udid) != nil else { return nil }
            return (simulators.tool, ["delete", udid])
        case .simulatorRuntime(let id):
            guard let simulators, DockerTool.isSafe(id) else { return nil }
            return (simulators.tool, ["runtime", "delete", id])
        }
    }

    func run(_ action: ToolCommand) -> String? {
        guard let (tool, arguments) = command(for: action) else { return "The tool that manages it isn't available." }
        let name = (tool.path as NSString).lastPathComponent
        guard tool.isTrusted else { return "The \(name) command isn't signed by its maker, so it wasn't run." }
        if case .simulatorDevice(let udid) = action {
            // simctl would shut down and delete a simulator that was started after the scan.
            guard let device = simulators?.list().items.first(where: { $0.id == "simulator:" + udid }) else { return "It's no longer there." }
            if device.inUseBy != nil { return "The simulator is running now." }
        }
        guard let result = tool.run(arguments, timeout: 300) else { return "\(name) didn't respond." }
        guard result.status == 0 else {
            let message = result.error.trimmingCharacters(in: .whitespacesAndNewlines)
            return message.isEmpty ? "\(name) reported an error." : message
        }
        return nil
    }
}
