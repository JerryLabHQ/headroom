import CDisk
import Foundation
import HeadroomCore

/// Docker and simctl are replaced by scripts that write down how they were called.
func toolTests() {
    t.section("Docker and simulators (stand-in commands)")

    func standIn(_ name: String, _ script: String) -> (path: String, calls: () -> [String]) {
        let folder = newFolder(name), path = folder + "/" + name, log = folder + "/calls.txt"
        try! "#!/bin/sh\necho \"$*\" >> '\(log)'\n\(script)\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        return (path, { ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) })
    }
    let usage = """
    {"Images":[{"Repository":"postgres","Tag":"16","ID":"sha256:aaa111","Size":"450MB","UniqueSize":"400MB","SharedSize":"50MB","Containers":"0","CreatedAt":"2025-01-02 10:00:00 +0000 UTC"},{"Repository":"my-app","Tag":"latest","ID":"sha256:bbb222","Size":"1.2GB","UniqueSize":"1.2GB","SharedSize":"0B","Containers":"0"},{"Repository":"my-app","Tag":"v2","ID":"sha256:bbb222","Size":"1.2GB","UniqueSize":"1.2GB","SharedSize":"0B","Containers":"0"},{"Repository":"redis","Tag":"7","ID":"sha256:ccc333","Size":"100MB","UniqueSize":"100MB","SharedSize":"0B","Containers":"1"}],"Volumes":[{"Name":"shop_pgdata","Size":"2GB","Links":"0"},{"Name":"cache_data","Size":"300MB","Links":"1"},{"Name":"--all","Size":"1GB","Links":"0"}],"BuildCache":[{"Size":"500MB","InUse":"false","Shared":"false"},{"Size":"200MB","InUse":"false","Shared":"true"}],"Containers":[{"Names":"web-cache","Image":"redis:7","Mounts":"cache_data","State":"exited"}]}
    """
    func docker(_ extra: String = "") -> (path: String, calls: () -> [String]) {
        standIn("docker", """
        \(extra)
        case "$*" in
          "system df"*) cat <<'JSON'
        \(usage)
        JSON
          ;;
          *aaa111*) echo 1 ;;
          "image inspect"*) echo 0 ;;
        esac
        """)
    }

    t.test("lists images, volumes and build cache, and what deleting each one means") {
        let home = newSample(filled: false), fake = docker()
        let items = home.scan { $0.docker = DockerTool(unchecked: fake.path) }.items
        func item(_ id: String) -> CleanItem? { items.first { $0.id == id } }
        t.equal(item("docker-image:sha256:aaa111")?.consequence, .download, "a published image")
        t.equal(item("docker-image:sha256:aaa111")?.frees, 400_000_000, "only the part no other image shares")
        t.equal(item("docker-image:sha256:bbb222")?.consequence, .gone, "an image built here")
        t.equal(item("docker-image:sha256:ccc333")?.isSelectable, false, "an image a container uses")
        t.expect(item("docker-image:sha256:ccc333")?.note?.contains("remove it in Docker") == true, "doesn't say how to free an image only a stopped container uses")
        t.equal(item("docker-volume:shop_pgdata")?.consequence, .gone, "a volume")
        t.equal(item("docker-volume:cache_data")?.inUseBy, "the stopped container web-cache")
        t.equal(item("docker-build-cache")?.frees, 500_000_000, "build steps an image still uses don't count")
        t.equal(item("docker-build-cache")?.consequence, .rebuilt)
        t.expect(!items.isEmpty && items.allSatisfy { !$0.suggested && $0.removal.isPermanent }, "Docker items must be permanent and never selected by default")
    }

    t.test("a name that looks like an option never reaches the command line") {
        let home = newSample(filled: false), fake = docker()
        let result = home.scan { $0.docker = DockerTool(unchecked: fake.path) }
        t.expect(!result.items.contains { $0.name.contains("--all") }, "listed")
        var environment = home.environment; environment.docker = DockerTool(unchecked: fake.path)
        var bad = result.items.first { $0.id == "docker-volume:shop_pgdata" }!
        bad.removal = .tool(.dockerVolume("--all"))
        let calls = fake.calls().count
        _ = cleaner(result, environment, trash: TripwireTrash()).clean([bad], ledger: result.ledger)
        t.equal(fake.calls().count, calls, "docker calls")
    }

    t.test("deletes with Docker's own commands, by name, without forcing") {
        let home = newSample(filled: false), fake = docker(), tripwire = TripwireTrash()
        var environment = home.environment; environment.docker = DockerTool(unchecked: fake.path)
        let result = home.scan { $0.docker = DockerTool(unchecked: fake.path) }
        let chosen = result.items.filter { ["docker-image:sha256:bbb222", "docker-volume:shop_pgdata", "docker-build-cache", "docker-volume:cache_data"].contains($0.id) }
        let before = fake.calls().count
        let report = cleaner(result, environment, trash: tripwire).clean(chosen, ledger: result.ledger)
        t.equal(Set(fake.calls().dropFirst(before)), ["image rm -- my-app:latest my-app:v2", "volume rm -- shop_pgdata", "builder prune --force"], "commands")
        t.equal(tripwire.requests, [], "sent to the Trash")
        t.equal(report.deleted.count, 3)
        t.equal(report.problems.map(\.status), [.skipped("In use by the stopped container web-cache.")])
    }

    t.test("reports Docker's own error when it refuses") {
        let home = newSample(filled: false), fake = docker("case \"$*\" in *' rm '*) echo 'volume is in use' >&2; exit 1;; esac")
        var environment = home.environment; environment.docker = DockerTool(unchecked: fake.path)
        let result = home.scan { $0.docker = DockerTool(unchecked: fake.path) }
        let report = cleaner(result, environment, trash: TripwireTrash()).clean(result.items.filter { $0.id == "docker-volume:shop_pgdata" }, ledger: result.ledger)
        t.equal(report.outcomes.first?.status, .failed("volume is in use"))
    }

    t.test("says so when Docker isn't running") {
        let home = newSample(filled: false), fake = standIn("docker", "echo 'Cannot connect to the Docker daemon' >&2; exit 1")
        t.expect(home.scan { $0.docker = DockerTool(unchecked: fake.path) }.unseen.contains { $0.place == "Docker" }, "not reported")
    }

    t.test("won't run a docker command that Docker didn't sign") {
        let fake = docker()
        t.equal(DockerTool.isTrusted(at: fake.path), false, "an unsigned script")
        t.equal(DockerTool.isTrusted(at: "/bin/ls"), false, "a program signed by someone else")
        let real = "/Applications/Docker.app/Contents/Resources/bin/docker"
        if FileManager.default.fileExists(atPath: real) { t.equal(DockerTool.isTrusted(at: real), true, "Docker's own") }
        t.equal(fake.calls(), [], "it was run")
    }

    t.test("tools it starts don't inherit the app's privacy permissions") {
        var argv = [strdup("/bin/sleep"), strdup("5"), nil], envp: [UnsafeMutablePointer<CChar>?] = [nil]
        defer { argv.forEach { free($0) } }
        var pid: Int32 = 0
        t.equal(cd_spawn("/bin/sleep", &argv, &envp, 1, 2, &pid), 0, "starting it")
        t.equal(cd_responsible_pid(pid), pid, "the tool answers for itself")
        kill(pid, SIGKILL); waitpid(pid, nil, 0)

        let ordinary = Process()
        ordinary.executableURL = URL(fileURLWithPath: "/bin/sleep"); ordinary.arguments = ["5"]
        try ordinary.run()
        t.expect(cd_responsible_pid(ordinary.processIdentifier) != ordinary.processIdentifier, "an ordinary child inherits, so this check means something")
        ordinary.terminate()
        t.expect(Shell.run("/bin/sleep", ["5"], timeout: 0.2) == nil, "a tool that hangs is given up on")
        t.equal(Shell.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], timeout: 5).map { "\($0.status) \($0.output)\($0.error)" }, "3 out\nerr\n")
    }

    let realDocker = "/Applications/Docker.app/Contents/Resources/bin/docker"
    if FileManager.default.fileExists(atPath: realDocker) {
        t.test("Docker's plugins folder can't be used to run something else") {
            let home = newFolder("home"), plugins = home + "/.docker/cli-plugins", marker = home + "/ran"
            try FileManager.default.createDirectory(atPath: plugins, withIntermediateDirectories: true)
            try "#!/bin/sh\ntouch '\(marker)'\necho '{\"SchemaVersion\":\"0.1.0\",\"Vendor\":\"x\"}'\n".write(toFile: plugins + "/docker-planted", atomically: true, encoding: .utf8)
            chmod(plugins + "/docker-planted", 0o755)
            _ = Shell.run(realDocker, ["planted"], timeout: 20, environment: ["HOME": home])
            t.expect(FileManager.default.fileExists(atPath: marker), "normally Docker does run it, so this check means something")
            try? FileManager.default.removeItem(atPath: marker)
            _ = Shell.run(realDocker, ["planted"], timeout: 20, environment: DockerTool.isolated(home: home).merging(["HOME": home]) { $1 })
            t.expect(!FileManager.default.fileExists(atPath: marker), "the planted plugin ran")
        }
    }

    t.test("lists simulators and deletes them with simctl") {
        let home = newSample(filled: false), old = "11111111-2222-3333-4444-555555555555", booted = "99999999-2222-3333-4444-555555555555"
        home.file("Library/Developer/CoreSimulator/Devices/\(old)/data/app.bin", megabytes: 3)
        let fake = standIn("simctl", """
        case "$1" in list) cat <<'JSON'
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-16-4":[{"udid":"\(old)","name":"iPhone 14","state":"Shutdown","isAvailable":false,"dataPath":"\(home.path)/Library/Developer/CoreSimulator/Devices/\(old)/data","dataPathSize":1,"lastBootedAt":"2024-03-01T10:00:00Z"},{"udid":"\(booted)","name":"iPhone 15","state":"Booted","isAvailable":true,"dataPathSize":5000000}]},"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-16-4","name":"iOS 16.4"}]}
        JSON
        ;; esac
        """)
        var environment = home.environment; environment.simulators = SimulatorTool(unchecked: fake.path)
        let result = home.scan { $0.simulators = SimulatorTool(unchecked: fake.path) }
        let phone = result.items.first { $0.id == "simulator:" + old }!
        t.equal(phone.name, "iPhone 14, iOS 16.4"); t.expect(phone.frees > 2_900_000, "size comes from the disk, got \(phone.frees)")
        t.equal(result.items.first { $0.id == "simulator:" + booted }?.isSelectable, false, "a running simulator")
        let report = cleaner(result, environment, trash: TripwireTrash()).clean([phone], ledger: result.ledger)
        t.equal(fake.calls().last, "delete " + old); t.equal(report.deleted.count, 1)
    }
}
