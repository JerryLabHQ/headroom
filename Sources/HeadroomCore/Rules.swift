import Foundation

/// A known place in the home folder, and what deleting its contents would mean.
struct LocationRule: Sendable {
    enum Shape: Sendable {
        case whole            // the folder is one item
        case children         // each thing in it is an item
        case grandchildren    // each thing in each of its folders is an item
        case container        // look inside, but never list the folder itself
    }
    var path: String
    var shape: Shape
    var category: Category
    var tool: String
    var what: String
    var consequence: Consequence
    var detail: String
    var suggest: Bool
    var note: String?
}

enum Rules {
    private static func rule(_ path: String, _ shape: LocationRule.Shape, _ category: Category, _ tool: String,
                             _ what: String, _ consequence: Consequence, _ detail: String,
                             suggest: Bool = true, note: String? = nil) -> LocationRule {
        LocationRule(path: path, shape: shape, category: category, tool: tool, what: what, consequence: consequence,
                     detail: detail, suggest: suggest, note: note)
    }
    private static func package(_ path: String, _ tool: String, _ shape: LocationRule.Shape = .whole,
                                what: String? = nil, detail: String? = nil, suggest: Bool = true, note: String? = nil) -> LocationRule {
        rule(path, shape, .packages, tool, what ?? "Packages \(tool) has downloaded before, kept in case they're needed again.",
             .download, detail ?? "\(tool) downloads each package again the next time a project needs it.", suggest: suggest, note: note)
    }
    private static func version(_ path: String, _ shape: LocationRule.Shape, _ tool: String, _ what: String) -> LocationRule {
        rule(path, shape, .toolchains, tool, what, .download,
             "You'd need to install this version again with \(tool). Anything you added to it, such as global packages, goes with it.",
             suggest: false, note: "Projects may depend on this version, so it's your decision.")
    }

    /// Paths are relative to the home folder.
    static let locations: [LocationRule] = [
        // Package managers
        package("Library/Caches/Homebrew", "Homebrew"),
        package(".npm/_cacache", "npm"),
        package(".npm/_npx", "npx", what: "Packages npx fetched to run a command once."),
        package(".npm/_prebuilds", "npm"),
        package(".npm/_libvips", "npm"),
        package("Library/pnpm/store", "pnpm"),
        package("Library/Caches/pnpm", "pnpm"),
        package("Library/Caches/Yarn", "Yarn"),
        package(".yarn/berry/cache", "Yarn"),
        package(".bun/install/cache", "Bun"),
        package("Library/Caches/pip", "pip"),
        package("Library/Caches/pypoetry/cache", "Poetry"),
        package("Library/Caches/pypoetry/artifacts", "Poetry"),
        rule("Library/Caches/pypoetry", .container, .packages, "Poetry", "", .unknown, ""),
        rule("Library/Caches/pypoetry/virtualenvs", .children, .toolchains, "Poetry",
             "A Python environment Poetry made for one of your projects.", .download,
             "Run poetry install in the project to make it again.", suggest: false,
             note: "The app can't tell which project uses it."),
        package(".cache/uv", "uv"),
        package(".cargo/registry/cache", "Cargo"),
        package(".cargo/registry/src", "Cargo", what: "Unpacked source code of Rust packages."),
        package(".cargo/git/db", "Cargo"),
        package(".cargo/git/checkouts", "Cargo"),
        package(".gradle/caches", "Gradle", what: "Libraries and build results shared by your Gradle projects."),
        package(".m2/repository", "Maven", suggest: false,
                note: "It can hold libraries you built and installed yourself, and those can't be downloaded."),
        package("go/pkg/mod", "Go"),
        rule("Library/Caches/go-build", .whole, .packages, "Go", "Compiled Go code kept to speed up builds.", .rebuilt, "Go rebuilds it as you compile."),
        package("Library/Caches/CocoaPods", "CocoaPods"),
        package("Library/Caches/org.carthage.CarthageKit", "Carthage"),
        package("Library/Caches/org.swift.swiftpm", "Swift Package Manager"),
        package("Library/Caches/composer", "Composer"),
        package("Library/Caches/deno", "Deno"),
        package("Library/Caches/typescript", "TypeScript", what: "Type definitions your editor fetched for JavaScript projects.",
                detail: "Your editor fetches them again when you open a project."),
        package("Library/Caches/node-gyp", "node-gyp"), package(".node-gyp", "node-gyp"), package(".cache/node-gyp", "node-gyp"),
        package("Library/Caches/electron", "Electron"), package("Library/Caches/electron-builder", "Electron"),
        package("Library/Caches/ms-playwright", "Playwright", .children, what: "A browser Playwright downloaded for automated tests.",
                detail: "Tests that use this browser stop working until you run playwright install."),
        package("Library/Caches/ms-playwright-go", "Playwright", what: "Browser automation files downloaded for tests."),
        package(".cache/puppeteer", "Puppeteer", what: "Browsers Puppeteer downloaded for automated tests.",
                detail: "Scripts that use them stop working until you run npx puppeteer browsers install."),
        package("Library/Caches/Cypress", "Cypress", what: "The Cypress test app.", detail: "Run cypress install to download it again."),
        package(".cache/prisma", "Prisma", what: "Database engines Prisma downloaded.", detail: "Prisma downloads them again when a project needs them."),
        package(".cache/pre-commit", "pre-commit"), package(".cache/node", "Corepack"), package(".cache/vscode-ripgrep", "VS Code"),
        package(".cache/huggingface/hub", "Hugging Face", .children, what: "An AI model or dataset.",
                detail: "It has to be downloaded again, which can take a while.", suggest: false,
                note: "Models can be very large, and some are later withdrawn."),
        package(".ollama/models", "Ollama", what: "AI models that run on this Mac.", detail: "Run ollama pull to download each model again.",
                suggest: false, note: "These are models you chose to install."),
        package(".u2net", "rembg", what: "An AI model that removes image backgrounds.", suggest: false, note: "Models can be slow to download again."),
        package(".sdkman/archives", "SDKMAN"), package(".rustup/downloads", "rustup"),
        package(".nvm/.cache/bin", "nvm", .children, what: "The download a Node version was installed from. The installed version doesn't need it."),
        rule(".nvm/.cache/src", .children, .packages, "nvm",
             "Node's source code and build files, left from compiling Node on this Mac. The installed version doesn't need them.",
             .download, "nvm downloads the source again only if you compile this version again."),

        // Installed versions
        version(".nvm/versions/node", .children, "nvm", "A version of Node.js, with any global packages you added to it."),
        version(".sdkman/candidates", .grandchildren, "SDKMAN", "A version of a Java SDK or tool."),
        version(".rustup/toolchains", .children, "rustup", "A version of the Rust compiler and its tools."),
        version(".pyenv/versions", .children, "pyenv", "A version of Python, with any packages you added to it."),
        version(".rbenv/versions", .children, "rbenv", "A version of Ruby, with any gems you added to it."),
        version(".asdf/installs", .grandchildren, "asdf", "A tool version."),
        version(".local/share/mise/installs", .grandchildren, "mise", "A tool version."),
        version(".local/share/uv/python", .children, "uv", "A version of Python."),
        version(".gradle/wrapper/dists", .children, "Gradle", "A version of Gradle that a project asked for."),
        version("Library/Java/JavaVirtualMachines", .children, "your IDE", "A Java development kit."),
        version("Library/Android/sdk", .whole, "Android Studio", "The Android development kit."),

        // Xcode
        rule("Library/Developer/Xcode/DerivedData", .children, .xcode, "Xcode", "Build results and indexes for one Xcode project.",
             .rebuilt, "Xcode makes it again the next time you build. The first build will be slower."),
        rule("Library/Developer/Xcode/Archives", .children, .xcode, "Xcode", "Apps you archived for release, with the files needed to read their crash reports.",
             .gone, "You can't make the same archive again.", suggest: false),
        rule("Library/Developer/Xcode/iOS DeviceSupport", .children, .xcode, "Xcode", "Files Xcode copied from an iPhone or iPad so it could debug on it.",
             .download, "Xcode copies them again when you connect a device running that version.", suggest: false,
             note: "You'd need a device that still runs this version."),
        rule("Library/Developer/CoreSimulator/Caches", .whole, .xcode, "Xcode", "Files that help simulators start faster.", .rebuilt, "Made again when a simulator starts."),
        rule("Library/Developer/CoreSimulator", .container, .xcode, "Xcode", "", .unknown, ""),
        rule("Library/Caches/com.apple.dt.Xcode", .whole, .xcode, "Xcode", "Files Xcode keeps so it loads faster.", .rebuilt, "Xcode makes them again."),
        rule(".android/avd", .children, .xcode, "Android Studio", "An Android emulator and everything stored on it.", .gone,
             "Apps and data on the emulator are lost.", suggest: false),

        // Caches that aren't purely caches
        rule("Library/Caches/JetBrains", .children, .appCaches, "JetBrains", "Indexes for a JetBrains editor, plus its Local History of your edits.",
             .gone, "The indexes are rebuilt, but Local History, which can recover code you never committed, is gone for good.",
             suggest: false, note: "Local History can't be rebuilt."),
        rule("Library/Caches/Google", .children, .appCaches, "Google", "", .rebuilt, ""),
        rule("Library/Caches", .children, .appCaches, "", "", .rebuilt, ""),

        // Logs
        rule(".npm/_logs", .whole, .logs, "npm", "Records of past npm commands.", .gone, "Old entries can't be recreated.", suggest: false),
        rule(".gradle/daemon", .whole, .logs, "Gradle", "Records from Gradle's background process.", .gone, "Old entries can't be recreated.", suggest: false),
        rule("Library/Logs", .children, .logs, "", "Records an app keeps to help find faults.", .gone,
             "The app starts a new log. Old entries can't be recreated.", suggest: false),

        // Containers only: something inside is listed instead
        rule(".npm", .container, .packages, "npm", "", .unknown, ""),
        rule(".nvm", .container, .toolchains, "nvm", "", .unknown, ""),
        rule(".sdkman", .container, .toolchains, "SDKMAN", "", .unknown, ""),
        rule(".rustup", .container, .toolchains, "rustup", "", .unknown, ""),
        rule(".cargo", .container, .packages, "Cargo", "", .unknown, ""),
        rule(".gradle", .container, .packages, "Gradle", "", .unknown, ""),
        rule(".bun", .container, .packages, "Bun", "", .unknown, ""),
    ]

    static func locationTable(home: String) -> [String: LocationRule] {
        Dictionary(locations.map { (home + "/" + $0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Folders inside a project that a tool can make again.
    struct ProjectRule: Sendable {
        var folder: String
        /// The project must contain one of these (a leading * matches an ending).
        var markers: [String]
        /// The folder itself must contain this.
        var inside: String?
        var what: String
        var consequence: Consequence
        var detail: String
        /// Reinstalling is only repeatable with one of these next to the project.
        var locks: [String] = []
    }

    static let project: [ProjectRule] = [
        ProjectRule(folder: "node_modules", markers: ["package.json"], what: "JavaScript packages this project depends on.",
                    consequence: .download, detail: "Run %@ in the project to download them again.",
                    locks: ["package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "bun.lockb"]),
        ProjectRule(folder: ".venv", markers: [], inside: "pyvenv.cfg", what: "A Python virtual environment: the packages this project depends on.",
                    consequence: .download, detail: "Make a new environment and install the project's requirements again.",
                    locks: ["requirements.txt", "pyproject.toml", "Pipfile", "Pipfile.lock", "poetry.lock", "uv.lock", "environment.yml", "setup.py"]),
        ProjectRule(folder: "Pods", markers: ["Podfile"], what: "CocoaPods libraries this project depends on.",
                    consequence: .download, detail: "Run pod install in the project to download them again.", locks: ["Podfile.lock"]),
        ProjectRule(folder: "target", markers: ["Cargo.toml", "pom.xml"], what: "Compiled output from Cargo or Maven.",
                    consequence: .rebuilt, detail: "The next build makes it again."),
        ProjectRule(folder: ".build", markers: ["Package.swift"], what: "Compiled output from Swift Package Manager.",
                    consequence: .rebuilt, detail: "The next build makes it again."),
        ProjectRule(folder: "build", markers: ["build.gradle", "build.gradle.kts"], what: "Compiled output from Gradle.",
                    consequence: .rebuilt, detail: "The next build makes it again."),
        ProjectRule(folder: ".gradle", markers: ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"],
                    what: "Gradle's record of what's already built.", consequence: .rebuilt, detail: "The next build makes it again."),
        ProjectRule(folder: ".next", markers: ["package.json"], what: "Build output from Next.js.", consequence: .rebuilt, detail: "The next build makes it again."),
        ProjectRule(folder: ".nuxt", markers: ["package.json"], what: "Build output from Nuxt.", consequence: .rebuilt, detail: "The next build makes it again."),
        ProjectRule(folder: ".turbo", markers: ["package.json"], what: "Turborepo's saved build results.", consequence: .rebuilt, detail: "The next build makes it again."),
        ProjectRule(folder: ".parcel-cache", markers: ["package.json"], what: "Parcel's saved build results.", consequence: .rebuilt, detail: "The next build makes it again."),
        ProjectRule(folder: ".angular", markers: ["angular.json"], what: "Angular's saved build results.", consequence: .rebuilt, detail: "The next build makes it again."),
        ProjectRule(folder: ".tox", markers: ["tox.ini", "pyproject.toml", "setup.cfg"], what: "Python environments made for testing.", consequence: .rebuilt, detail: "The next test run makes them again."),
        ProjectRule(folder: ".mypy_cache", markers: [], what: "Saved results from the mypy type checker.", consequence: .rebuilt, detail: "The next check makes them again."),
        ProjectRule(folder: ".dart_tool", markers: ["pubspec.yaml"], what: "Dart and Flutter build files.", consequence: .rebuilt, detail: "The next build makes them again."),
        ProjectRule(folder: ".terraform", markers: ["*.tf"], what: "Terraform plugins and modules.", consequence: .download, detail: "Run terraform init to download them again.", locks: [".terraform.lock.hcl"]),
    ]
    static let projectByFolder: [String: ProjectRule] = {
        var table = Dictionary(uniqueKeysWithValues: project.map { ($0.folder, $0) })
        for alias in ["venv", "env", ".env"] { table[alias] = table[".venv"] }
        return table
    }()

    static func installCommand(lock: String?) -> String {
        switch lock {
        case "yarn.lock": "yarn install"
        case "pnpm-lock.yaml": "pnpm install"
        case "bun.lock", "bun.lockb": "bun install"
        case "package-lock.json", "npm-shrinkwrap.json": "npm ci"
        default: "npm install"
        }
    }

    /// Cache folders that Chrome-based apps keep among their settings.
    static let browserCaches: Set<String> = [
        "Code Cache", "GPUCache", "CachedData", "CachedExtensionVSIXs", "DawnCache", "DawnGraphiteCache",
        "DawnWebGPUCache", "GrShaderCache", "GraphiteDawnCache", "ShaderCache", "component_crx_cache", "extensions_crx_cache",
    ]

    /// Folders Finder shows as a single file. They're measured, but nothing inside is offered.
    static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "photoslibrary", "aplibrary", "musiclibrary", "tvlibrary", "imovielibrary",
        "fcpbundle", "logicx", "band", "rtfd", "pages", "numbers", "key", "xcarchive", "sparsebundle", "plugin", "vst",
        "vst3", "component", "utm", "parallels", "pvm", "vmwarevm", "theater", "photolibrary", "wineskin", "prefpane",
    ]
    static let installerExtensions: Set<String> = ["dmg", "pkg", "mpkg", "iso", "xip"]
}
