import Foundation
import Darwin
import EfbyGitDeskApplication
import EfbyGitDeskDomain

public actor GitAdapter: GitRepositoryPort {
    private var executable: String?
    private let runner = ProcessRunner()
    private let vault: KeychainVault
    private let helper: String
    private let allowLocalRemotes: Bool
    public init(executable: String? = nil, vault: KeychainVault, credentialHelper: String,
                allowLocalRemotes: Bool = false) {
        self.executable = executable; self.vault = vault
        self.helper = credentialHelper; self.allowLocalRemotes = allowLocalRemotes
    }
    public func version() async throws -> String {
        try await GitExecutableResolver().version(at: executablePath())
    }
    public func executablePath() async throws -> String {
        if let executable { return executable }
        let found = try await GitExecutableResolver().resolve()
        try Task.checkCancellation()
        executable = found
        return found
    }
    public func configureExecutable(path: String?) async throws {
        let found = try await GitExecutableResolver().resolve(preferred: path)
        try Task.checkCancellation()
        executable = found
    }
    private func run(_ arguments: [String], directory: String, trusted: Bool = false,
                     input: Data? = nil, environment: [String: String] = [:],
                     limit: Int = 16 * 1024 * 1024, allowFailure: Bool = false, timeout: TimeInterval = 90) async throws -> ProcessResult {
        try Task.checkCancellation()
        let base = ["--no-replace-objects", "-c", "core.pager=cat", "-c", "color.ui=false",
                    "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false"]
        let safe = trusted ? [] : ["-c", "core.hooksPath=/dev/null", "-c", "core.attributesFile=/dev/null"]
        var env = ["GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1",
                   "GIT_OPTIONAL_LOCKS": "0", "GIT_PAGER": "cat", "GIT_EDITOR": "true",
                   "GIT_LITERAL_PATHSPECS": "1", "LC_ALL": "en_US.UTF-8"]
        if !trusted { env["GIT_CONFIG_NOSYSTEM"] = "1"; env["GIT_CONFIG_GLOBAL"] = "/dev/null" }
        environment.forEach { env[$0] = $1 }
        let path = try await executablePath()
        let result = try await runner.run(executable: path, arguments: base + safe + arguments,
                                          directory: directory, input: input, environment: env, limit: limit, timeout: timeout)
        if result.drainTimedOut {
            throw DeskError("La salida de Git quedó abierta tras finalizar el proceso. Actualiza y verifica el estado antes de repetir la operación.")
        }
        if result.status != 0 && !allowFailure {
            var text = String(decoding: result.error, as: UTF8.self)
            text = text.replacingOccurrences(of: #"https?://[^/\s@]+@"#, with: "https://[credencial]@", options: .regularExpression)
            throw DeskError(text.isEmpty ? "Git no pudo completar la operación." : String(text.prefix(2_000)))
        }
        return result
    }
    private func complete(_ result: ProcessResult) throws -> Data {
        guard !result.truncated else { throw DeskError("El resultado supera el límite de 16 MB. El inventario no se presenta como completo.") }
        return result.output
    }
    public func discover(path: String) async throws -> Repository {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        let bare = try await run(["rev-parse", "--is-bare-repository"], directory: canonical)
        guard bare.text.trimmingCharacters(in: .whitespacesAndNewlines) == "false" else { throw DeskError("Los repositorios bare no tienen área de trabajo compatible con este MVP.") }
        let root = try await run(["rev-parse", "--show-toplevel"], directory: canonical).text.trimmingCharacters(in: .whitespacesAndNewlines)
        let git = try await run(["rev-parse", "--absolute-git-dir"], directory: root).text.trimmingCharacters(in: .whitespacesAndNewlines)
        let common = try await run(["rev-parse", "--path-format=absolute", "--git-common-dir"], directory: root).text.trimmingCharacters(in: .whitespacesAndNewlines)
        let sparse = try await run(["config", "--bool", "core.sparseCheckout"], directory: root, allowFailure: true)
        guard sparse.text.trimmingCharacters(in: .whitespacesAndNewlines) != "true" else {
            throw DeskError("Se detectó sparse checkout. Este MVP conserva el repositorio y no lo abre para edición.")
        }
        let shallow = try await run(["rev-parse", "--is-shallow-repository"], directory: root).text.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        let partial = try await run(["config", "--get", "extensions.partialClone"], directory: root, allowFailure: true).status == 0
        let superproject = try await run(["rev-parse", "--show-superproject-working-tree"], directory: root).text.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = shallow ? "Clon shallow: historial incompleto; solo inspección." : (partial ? "Clon parcial: no se descargarán objetos implícitamente; solo inspección." : (!superproject.isEmpty ? "Submódulo: solo inspección en este MVP." : nil))
        let canonicalCommon = URL(fileURLWithPath: common).resolvingSymlinksInPath().path
        return Repository(path: URL(fileURLWithPath: root).resolvingSymlinksInPath().path,
                          gitDirectory: URL(fileURLWithPath: git).resolvingSymlinksInPath().path,
                          commonDirectory: canonicalCommon,
                          name: URL(fileURLWithPath: root).lastPathComponent, inspectionReason: reason,
                          identity: try directoryIdentity(canonicalCommon).current)
    }
    public func directoryIdentity(_ path: String) throws -> GitDirectoryIdentity {
        let url = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        var info = stat()
        guard url.path == path else { throw RepositoryIdentityChangedError() }
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw DeskError("No se pudo verificar la identidad del directorio Git.")
        }
        let values = try url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeSupportsPersistentIDsKey])
        let volume = values.volumeSupportsPersistentIDs == false ? nil : values.volumeUUIDString.flatMap(UUID.init(uuidString:))
        return GitDirectoryIdentity(volume: volume, device: UInt64(bitPattern: Int64(info.st_dev)),
                                    inode: info.st_ino, birthSeconds: info.st_birthtimespec.tv_sec,
                                    birthNanoseconds: info.st_birthtimespec.tv_nsec)
    }
    public func snapshot(_ repository: Repository) async throws -> RepositorySnapshot {
        if !repository.trusted || repository.inspectionReason != nil || repository.linkedWorktree {
            let head = try await run(["rev-parse", "--verify", "HEAD"], directory: repository.path, allowFailure: true)
            let branch = try await run(["symbolic-ref", "--quiet", "--short", "HEAD"], directory: repository.path, allowFailure: true)
            return RepositorySnapshot(head: head.status == 0 ? head.text.trimmingCharacters(in: .whitespacesAndNewlines) : "",
                                      branch: branch.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard repository.identity != nil, try directoryIdentity(repository.commonDirectory).current == repository.identity else {
            throw RepositoryIdentityChangedError()
        }
        let result = try await run(["status", "--porcelain=v2", "-z", "--branch"], directory: repository.path, trusted: true)
        return GitParsers.status(try complete(result))
    }
    public func branches(_ repository: Repository) async throws -> [Branch] {
        let result = try await run(["for-each-ref", "--format=%(refname)%00%(objectname)%00%(upstream:short)%00%(HEAD)",
                                    "refs/heads", "refs/remotes"], directory: repository.path)
        let text = String(decoding: try complete(result), as: UTF8.self)
        return text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard fields.count == 4 else { return nil }
            return Branch(reference: String(fields[0]), oid: String(fields[1]), upstream: String(fields[2]), current: fields[3] == "*")
        }
    }
    public func history(_ repository: Repository, tips: [String], offset: Int, search: String) async throws -> [Commit] {
        let tips = Array(Set(tips.filter(ComparisonPair.validOID))).sorted()
        guard !tips.isEmpty else { return [] }
        guard tips.count <= 2_000, offset >= 0 else { throw DeskError("Demasiadas referencias para esta consulta de historial.") }
        let search = search.trimmingCharacters(in: .whitespacesAndNewlines)
        // Resolve only hexadecimal object prefixes, never user-supplied revision expressions.
        if (4...64).contains(search.utf8.count), search.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) {
            let output = try complete(await run(["rev-parse", "--disambiguate=" + search.lowercased()], directory: repository.path))
            let candidates = String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init).filter(ComparisonPair.validOID)
            guard candidates.count <= 64 else { throw DeskError("El SHA abreviado coincide con demasiados objetos. Escribe más caracteres.") }
            var matches: [String] = []
            for oid in candidates {
                let type = try await run(["cat-file", "-t", oid], directory: repository.path)
                guard type.text.trimmingCharacters(in: .whitespacesAndNewlines) == "commit" else { continue }
                let outside = try await run(["rev-list", "--count", oid, "--not"] + tips + ["--"], directory: repository.path)
                if outside.text.trimmingCharacters(in: .whitespacesAndNewlines) == "0" { matches.append(oid) }
            }
            // --skip switches Git back to walking ancestors, even with --no-walk.
            // At most 64 candidates fit in one page; never append pagination flags here.
            guard !matches.isEmpty, offset == 0 else { return [] }
            return try GitParsers.history(complete(await run([
                "log", "--no-walk=sorted", "--date=iso-strict",
                "--format=%H%x00%P%x00%s%x00%an%x00%aI%x00%D%x00"
            ] + matches + ["--"], directory: repository.path)))
        }
        var arguments = ["log", "--topo-order", "--date=iso-strict", "--max-count=100", "--skip=\(offset)",
                         "--format=%H%x00%P%x00%s%x00%an%x00%aI%x00%D%x00"]
        if !search.isEmpty { arguments += ["--fixed-strings", "--regexp-ignore-case", "--grep=" + search] }
        arguments += tips + ["--"]
        return try GitParsers.history(complete(await run(arguments, directory: repository.path)))
    }
    public func comparisonOrder(_ repository: Repository, tips: [String], selected: [String]) async throws -> [String] {
        guard selected.count == 2, Set(selected).count == 2, selected.allSatisfy(ComparisonPair.validOID),
              !tips.isEmpty, tips.count <= 2_000, tips.allSatisfy(ComparisonPair.validOID) else {
            throw DeskError("La comparación requiere dos commits válidos y referencias de historial.")
        }
        // Keep exactly the history's topology, including unrelated branches and skewed dates.
        let output = try complete(await run(["rev-list", "--topo-order"] + tips.sorted() + ["--"], directory: repository.path))
        let wanted = Set(selected)
        let order = String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init).filter { wanted.contains($0) }
        guard order.count == 2 else { throw DeskError("Uno de los commits ya no pertenece al historial disponible.") }
        return order.reversed()
    }
    public func changes(_ repository: Repository, context: DiffContext) async throws -> [FileChange] {
        if context == .staged || context == .working {
            try requireTrust(repository)
            let state = try await snapshot(repository)
            return state.files.filter { context == .staged ? $0.staged : $0.unstaged }
        }
        let args = try await diffArguments(repository, context: context, inventory: true)
        return try GitParsers.changes(complete(await run(args, directory: repository.path)))
    }
    public func allFiles(_ repository: Repository, context: DiffContext) async throws -> [FileChange] {
        let arguments: [String]
        switch context {
        case .commits(let pair):
            try await verify(pair.target, repository: repository)
            arguments = ["ls-tree", "-r", "-z", "--full-tree", pair.target]
        case .commit(let oid, _):
            try await verify(oid, repository: repository)
            arguments = ["ls-tree", "-r", "-z", "--full-tree", oid]
        case .staged, .working:
            try requireTrust(repository)
            arguments = ["ls-files", "--cached", "-z", "--"]
        }
        let data = try complete(await run(arguments, directory: repository.path, trusted: repository.trusted))
        let paths: [Data]
        switch context {
        case .commits, .commit: paths = try GitParsers.treeFiles(data)
        case .staged, .working:
            let records: [Data.SubSequence] = data.split(separator: UInt8(0))
            paths = records.map { Data($0) }
        }
        return Array(Set(paths)).sorted { $0.lexicographicallyPrecedes($1) }
            .map { FileChange(path: $0, status: "=") }
    }
    public func declarationHits(_ repository: Repository, context: DiffContext, names: [String]) async throws -> [DeclarationHit] {
        let names = Array(names.filter { $0.range(of: #"^[A-Za-z_$][A-Za-z0-9_$]*$"#, options: .regularExpression) != nil }.prefix(80))
        guard !names.isEmpty else { return [] }
        var hits: [DeclarationHit] = []
        var start = 0
        while start < names.count, hits.count < 400 {
            let end = min(start + 25, names.count)
            let joined = names[start..<end].joined(separator: "|")
            start = end
            let pattern = "(^|[^A-Za-z0-9_$.])((async|export|public|private|protected|static|abstract|override|readonly|factory|external)[[:space:]]+)*(def|class|function|interface|enum|mixin|extension)[[:space:]]+(" + joined + ")([^A-Za-z0-9_$]|$)|(^|[^A-Za-z0-9_$.])(" + joined + ")[[:space:]]*(<[^;]{0,120}>)?[[:space:]]*\\([^;\\n]{0,180}\\)[[:space:]]*(->|[[:space:]]*:|[[:space:]]*\\{|[[:space:]]*=>)|^[[:space:]]*((public|private|protected|static|async|override|abstract|readonly|get|set|export|declare|default)[[:space:]]+)*(" + joined + ")[[:space:]]*(<[^;(]{0,60}>)?[[:space:]]*\\("
            hits.append(contentsOf: try await declarationSearch(repository, context: context, pattern: pattern))
        }
        return Array(hits.prefix(400))
    }
    private func declarationSearch(_ repository: Repository, context: DiffContext, pattern: String) async throws -> [DeclarationHit] {
        var arguments = ["grep", "-z", "-n", "-I", "--no-textconv", "--no-color", "-E", pattern]
        let prefix: String
        switch context {
        case .commits(let pair):
            try await verify(pair.target, repository: repository)
            arguments.append(pair.target)
            prefix = pair.target + ":"
        case .commit(let oid, _):
            try await verify(oid, repository: repository)
            arguments.append(oid)
            prefix = oid + ":"
        case .staged:
            try requireTrust(repository)
            arguments.append("--cached")
            prefix = ""
        case .working:
            try requireTrust(repository)
            prefix = ""
        }
        arguments.append("--")
        arguments.append(contentsOf: [":(glob)**/*.py", ":(glob)**/*.pyi", ":(glob)**/*.pyw", ":(glob)**/*.js", ":(glob)**/*.jsx", ":(glob)**/*.mjs", ":(glob)**/*.cjs", ":(glob)**/*.ts", ":(glob)**/*.tsx", ":(glob)**/*.mts", ":(glob)**/*.cts", ":(glob)**/*.dart",
            ":(glob,exclude)**/node_modules/**", ":(glob,exclude)**/dist/**", ":(glob,exclude)**/.next/**",
            ":(glob,exclude)**/build/**", ":(glob,exclude)**/coverage/**", ":(glob,exclude)**/vendor/**"])
        let result = try await run(arguments, directory: repository.path, trusted: repository.trusted,
            environment: ["GIT_LITERAL_PATHSPECS": "0"], limit: 2 * 1024 * 1024, allowFailure: true)
        if result.status != 0 && result.status != 1 && result.output.isEmpty { return [] }
        return Self.grepHits(result.output, prefix: prefix)
    }
    private static func grepHits(_ data: Data, prefix: String) -> [DeclarationHit] {
        var hits: [DeclarationHit] = []
        var paths = Set<String>()
        let records: [Data.SubSequence] = data.split(separator: 10, omittingEmptySubsequences: true)
        for record in records.prefix(400) {
            let fields: [Data.SubSequence] = record.split(separator: 0, omittingEmptySubsequences: false)
            guard fields.count >= 3,
                  let raw = String(data: Data(fields[0]), encoding: .utf8),
                  let lineText = String(data: Data(fields[1]), encoding: .utf8),
                  let line = Int(lineText),
                  let text = String(data: Data(fields[2]), encoding: .utf8) else { continue }
            let path = prefix.isEmpty || !raw.hasPrefix(prefix) ? raw : String(raw.dropFirst(prefix.count))
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            guard ["py", "pyi", "pyw", "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts", "dart"].contains(ext) else { continue }
            if !paths.contains(path) {
                if paths.count >= 80 { continue }
                paths.insert(path)
            }
            hits.append(DeclarationHit(path: path, line: line, text: text))
        }
        return hits
    }
    public func diff(_ repository: Repository, context: DiffContext, file: FileChange) async throws -> String {
        guard let path = file.utf8Path else {
            return "La ruta conserva sus bytes originales. Este visor no representa texto para nombres no UTF-8."
        }
        if context == .working || context == .staged { try requireTrust(repository) }
        if context == .working && file.status == "?" {
            let url = URL(fileURLWithPath: repository.path).appendingPathComponent(path)
            let canonical = url.resolvingSymlinksInPath().path
            guard canonical.hasPrefix(repository.path + "/") else { return "Enlace simbólico o ruta fuera del repositorio; no se lee su destino." }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 2_000_000 else {
                return "Archivo sin seguimiento: supera el límite textual de 2 MB. Permanece en el inventario."
            }
            let bytes = try Data(contentsOf: url)
            guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else { return "Archivo binario o no UTF-8 sin seguimiento." }
            return text
        }
        var args = try await diffArguments(repository, context: context, inventory: false)
        args += [path]
        if let old = file.oldPath, let oldPath = String(data: old, encoding: .utf8) { args.append(oldPath) }
        let result = try await run(args, directory: repository.path, trusted: repository.trusted, limit: 2_000_000)
        let summary: String
        if result.text.contains("Binary files ") { summary = "Archivo binario: Git informa el cambio sin representación textual.\n\n" }
        else if result.text.contains("version https://git-lfs.github.com/spec/v1") { summary = "Puntero Git LFS: se comparan referencias; no se descarga el contenido.\n\n" }
        else if result.text.contains("Subproject commit") { summary = "Submódulo: cambio de referencia del repositorio anidado.\n\n" }
        else if result.text.contains("mode 120000") { summary = "Enlace simbólico: se compara el destino textual del enlace.\n\n" }
        else { summary = "" }
        return summary + result.text + (result.truncated ? "\n\n[Diff truncado a 2 MB; el archivo permanece en el inventario.]" : "")
    }
    public func fileComparison(_ repository: Repository, context: DiffContext, file: FileChange) async throws -> FileComparison {
        if context == .working || context == .staged { try requireTrust(repository) }
        let patch = try await diff(repository, context: context, file: file)
        let reader = GitComparisonReader(repository: repository) { [self] arguments, limit, allowFailure in
            try await run(arguments, directory: repository.path, trusted: repository.trusted,
                          limit: limit, allowFailure: allowFailure)
        }
        return try await reader.load(context: context, file: file, patch: patch)
    }
    private func diffArguments(_ repository: Repository, context: DiffContext, inventory: Bool) async throws -> [String] {
        var args = ["-c", "diff.suppressBlankEmpty=false", "diff", "--no-ext-diff", "--no-textconv"]
        if inventory { args += ["--name-status", "-z", "--find-renames"] }
        else { args += ["--unified=3", "--find-renames", "--output-indicator-new=+", "--output-indicator-old=-", "--output-indicator-context= "] }
        switch context {
        case .commits(let pair):
            try await verify(pair.base, repository: repository); try await verify(pair.target, repository: repository)
            args += [pair.base, pair.target]
        case .staged: args += ["--cached"]
        case .working: break
        case .commit(let oid, let parent):
            try await verify(oid, repository: repository)
            let parents = try await run(["show", "-s", "--format=%P", oid], directory: repository.path).text
                .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
            if parents.isEmpty {
                let empty = try await run(["hash-object", "-t", "tree", "--stdin"], directory: repository.path, input: Data()).text.trimmingCharacters(in: .whitespacesAndNewlines)
                args += [empty, oid]
            } else {
                guard parents.indices.contains(parent) else { throw DeskError("Padre del commit no válido.") }
                args += [parents[parent], oid]
            }
        }
        return args + ["--"]
    }
    private func verify(_ oid: String, repository: Repository) async throws {
        guard ComparisonPair.validOID(oid) else { throw DeskError("OID no válido.") }
        _ = try await run(["cat-file", "-e", oid + "^{commit}"], directory: repository.path)
    }
    public func remotes(_ repository: Repository) async throws -> [String] {
        let result = try await run(["remote"], directory: repository.path)
        return result.text.split(separator: "\n").map(String.init)
    }
    public func legacyBitbucketSSHHostNeedsUpdate(_ repository: Repository, remote: String) async throws -> Bool {
        try requireTrust(repository)
        guard !remote.hasPrefix("-"), try await remotes(repository).contains(remote) else {
            throw DeskError("Selecciona un remoto válido.")
        }
        let fetchURLs = try await rawRemoteConfigValues("remote.\(remote).url", repository: repository)
        let pushURLs = try await rawRemoteConfigValues("remote.\(remote).pushurl", repository: repository)
        guard (fetchURLs + pushURLs).contains(where: { migratedLegacySSHURL($0) != nil }) else { return false }
        guard fetchURLs.count == 1, pushURLs.count <= 1 else { return true }
        // A custom Git URL rewrite already determines the effective host.
        let fetchDestination = try? await destination(repository, remote: remote, push: false)
        let pushDestination = try? await destination(repository, remote: remote, push: true)
        return fetchDestination == fetchURLs[0] && pushDestination == (pushURLs.first ?? fetchURLs[0])
    }
    public func migrateLegacyBitbucketSSHRemote(_ repository: Repository, remote: String) async throws -> Bool {
        try await mutable(repository)
        guard !remote.hasPrefix("-"), try await remotes(repository).contains(remote) else {
            throw DeskError("Selecciona un remoto válido.")
        }
        let fetchKey = "remote.\(remote).url"
        let pushKey = "remote.\(remote).pushurl"
        let fetchURLs = try await rawRemoteConfigValues(fetchKey, repository: repository)
        let pushURLs = try await rawRemoteConfigValues(pushKey, repository: repository)
        let newFetch = fetchURLs.first.flatMap(migratedLegacySSHURL)
        let newPush = pushURLs.first.flatMap(migratedLegacySSHURL)
        guard newFetch != nil || newPush != nil else { return false }
        guard fetchURLs.count == 1, pushURLs.count <= 1 else {
            throw DeskError("Hay varios destinos remotos; no se modificó la configuración Git.")
        }
        // Validate every destination before changing either one. Never rewrite a different provider.
        for value in fetchURLs + pushURLs { try validateRemote(value) }
        // Git expands url.*.insteadOf and pushInsteadOf. Leave custom rewrites intact.
        let fetchDestination = try? await destination(repository, remote: remote, push: false)
        let pushDestination = try? await destination(repository, remote: remote, push: true)
        guard fetchDestination == fetchURLs[0], pushDestination == (pushURLs.first ?? fetchURLs[0]) else {
            return false
        }
        var replacedPush = false
        do {
            if let oldPush = pushURLs.first, let newPush {
                try await replaceRemoteConfigValue(pushKey, old: oldPush, new: newPush, repository: repository)
                replacedPush = true
            }
            if let newFetch {
                try await replaceRemoteConfigValue(fetchKey, old: fetchURLs[0], new: newFetch, repository: repository)
            }
        } catch {
            if replacedPush, let oldPush = pushURLs.first, let newPush {
                // Restore the original push destination if the fetch rewrite failed.
                do {
                    try await replaceRemoteConfigValue(pushKey, old: newPush, new: oldPush, repository: repository)
                } catch {
                    throw DeskError("La actualización del remoto quedó incompleta. Revisa las URLs de lectura y publicación antes de sincronizar.")
                }
            }
            throw error
        }
        guard try await rawRemoteConfigValues(fetchKey, repository: repository) == [newFetch ?? fetchURLs[0]],
              try await rawRemoteConfigValues(pushKey, repository: repository) == [newPush ?? pushURLs.first].compactMap({ $0 }) else {
            throw DeskError("No se pudo verificar la actualización del remoto Git. Revisa su configuración antes de sincronizar.")
        }
        return true
    }
    private func rawRemoteConfigValues(_ key: String, repository: Repository) async throws -> [String] {
        let result = try await run(["config", "--local", "--null", "--get-all", key],
                                   directory: repository.path, trusted: true, limit: 16_384, allowFailure: true)
        guard !result.truncated else { throw DeskError("La configuración del remoto supera el límite permitido.") }
        if result.status == 1 { return [] }
        guard result.status == 0 else { throw DeskError("No se pudo leer la configuración local del remoto.") }
        return try result.output.split(separator: 0).map { bytes in
            guard let value = String(data: Data(bytes), encoding: .utf8) else {
                throw DeskError("La configuración del remoto no es UTF-8 válida.")
            }
            return value
        }
    }
    private func replaceRemoteConfigValue(_ key: String, old: String, new: String, repository: Repository) async throws {
        _ = try await run(["config", "--local", "--fixed-value", "--replace-all", key, new, old],
                          directory: repository.path, trusted: true)
    }
    public func remoteSupported(_ repository: Repository, remote: String) async -> Bool {
        do {
            _ = try await destination(repository, remote: remote, push: false)
            _ = try await destination(repository, remote: remote, push: true)
            return true
        } catch { return false }
    }
    public func message(_ repository: Repository, oid: String) async throws -> String {
        try await verify(oid, repository: repository)
        return try await run(["show", "-s", "--format=%B", oid], directory: repository.path).text
    }
    private func destination(_ repository: Repository, remote: String, push: Bool) async throws -> String {
        guard try await remotes(repository).contains(remote), !remote.hasPrefix("-") else { throw DeskError("Selecciona un remoto válido.") }
        var args = ["remote", "get-url"]
        if push { args.append("--push") }
        args += ["--all", remote]
        let values = try await run(args, directory: repository.path, trusted: true).text.split(separator: "\n").map(String.init)
        guard values.count == 1 else { throw DeskError("Hay varios destinos remotos; este MVP requiere un destino único.") }
        try validateRemote(values[0])
        return values[0]
    }
    public func validateRemote(_ value: String) throws {
        if allowLocalRemotes && value.hasPrefix("/") { return }
        for host in ["bitbucket.org", "ssh.bitbucket.org"] {
            let prefix = "git@\(host):"
            if value.lowercased().hasPrefix(prefix), validBitbucketPath(String(value.dropFirst(prefix.count))) { return }
        }
        if let url = URLComponents(string: value), url.scheme?.lowercased() == "ssh",
           url.user == "git", url.password == nil, url.query == nil, url.fragment == nil,
           let host = url.host?.lowercased(),
           ((["bitbucket.org", "ssh.bitbucket.org"].contains(host) && (url.port == nil || url.port == 22))
            || (host == "altssh.bitbucket.org" && url.port == 443)),
           url.path.hasPrefix("/"), validBitbucketPath(String(url.path.dropFirst())) { return }
        if let url = URLComponents(string: value), url.scheme?.lowercased() == "https", url.host?.lowercased() == "bitbucket.org",
           url.port == nil, url.password == nil, url.user == nil || url.user == "x-bitbucket-api-token-auth",
           url.query == nil, url.fragment == nil, url.path.hasPrefix("/"),
           validBitbucketPath(String(url.path.dropFirst())) { return }
        throw DeskError("La integración remota de este MVP admite URLs HTTPS/SSH de Bitbucket Cloud. El trabajo local sigue disponible.")
    }
    private func migratedLegacySSHURL(_ value: String) -> String? {
        let prefix = "git@bitbucket.org:"
        if value.lowercased().hasPrefix(prefix), validBitbucketPath(String(value.dropFirst(prefix.count))) {
            return "git@ssh.bitbucket.org:" + value.dropFirst(prefix.count)
        }
        guard var url = URLComponents(string: value), url.scheme?.lowercased() == "ssh",
              url.user == "git", url.password == nil, url.host?.lowercased() == "bitbucket.org",
              url.port == nil || url.port == 22, url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), validBitbucketPath(String(url.path.dropFirst())) else { return nil }
        url.host = "ssh.bitbucket.org"
        return url.string
    }
    private func validBitbucketPath(_ path: String) -> Bool {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 2 else { return false }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        return segments.allSatisfy { segment in
            !segment.isEmpty && segment != "." && segment != ".."
                && !segment.unicodeScalars.contains(where: { forbidden.contains($0) })
                && !segment.contains("@") && !segment.contains(":")
                && !segment.contains("?") && !segment.contains("#") && !segment.contains("\\")
        }
    }
    private func network(_ args: [String], repository: Repository, profile: ConnectionProfile?, timeout: TimeInterval = 90, environment: [String: String] = [:]) async throws -> ProcessResult {
        var arguments = ["-c", "http.followRedirects=false", "-c", "protocol.allow=never",
                         "-c", "protocol.https.allow=always", "-c", "protocol.ssh.allow=always"]
        if allowLocalRemotes { arguments += ["-c", "protocol.file.allow=always"] }
        var env = environment
        var credential: String?
        if let profile, args.contains(where: { URL(string: $0)?.scheme == "https" }) {
            guard FileManager.default.isExecutableFile(atPath: helper) else { throw DeskError("No se encontró el helper firmado de credenciales. Usa el paquete .app o transporte SSH heredado.") }
            credential = try await vault.operation(profile: profile)
            env["GIT_ASKPASS"] = helper; env["EFBY_CREDENTIAL_OPERATION"] = credential
            arguments += ["-c", "credential.helper="]
        }
        do {
            let result = try await run(arguments + args, directory: repository.path, trusted: true, environment: env, timeout: timeout)
            if let credential { try? await vault.delete(id: credential) }
            return result
        } catch {
            if let credential { try? await vault.delete(id: credential) }
            throw error
        }
    }
    private func requireTrust(_ repository: Repository) throws {
        guard repository.trusted else { throw DeskError("Esta acción requiere confiar en el repositorio.") }
    }
    private func mutable(_ repository: Repository) async throws {
        try requireTrust(repository)
        guard !repository.linkedWorktree else { throw DeskError("La edición de worktrees vinculados no está habilitada.") }
        let actual = try await discover(path: repository.path)
        guard actual.inspectionReason == nil else { throw DeskError(actual.inspectionReason!) }
        guard actual.gitDirectory == repository.gitDirectory, actual.commonDirectory == repository.commonDirectory, actual.identity == repository.identity else {
            throw DeskError("La identidad del repositorio cambió. Vuelve a abrirlo.")
        }
    }
    public func execute(_ action: GitAction, repository: Repository, profile: ConnectionProfile?) async throws -> String {
        try await mutable(repository)
        try Task.checkCancellation()
        let state = try await snapshot(repository)
        switch action {
        case .stage(let paths):
            return try await run(["add", "--pathspec-from-file=-", "--pathspec-file-nul"], directory: repository.path, trusted: true, input: pathInput(paths)).text
        case .unstage(let paths):
            let args = state.head.isEmpty ? ["rm", "--cached", "--pathspec-from-file=-", "--pathspec-file-nul"] :
                ["restore", "--staged", "--pathspec-from-file=-", "--pathspec-file-nul"]
            return try await run(args, directory: repository.path, trusted: true, input: pathInput(paths)).text
        case .discardPending(let changes):
            guard !changes.isEmpty, changes.allSatisfy({ $0.unstaged && !$0.conflict }) else {
                throw DeskError("Selecciona cambios pendientes sin conflictos.")
            }
            let current = Dictionary(uniqueKeysWithValues: state.files.map { ($0.path, $0) })
            guard changes.allSatisfy({ current[$0.path] == $0 }) else {
                throw DeskError("Los cambios pendientes variaron. Actualiza la vista antes de descartarlos.")
            }
            let tracked = changes.filter { $0.status != "?" }.map(\.path)
            let untracked = changes.filter { $0.status == "?" }
            // Git clean accepts string pathspecs only; reject names whose raw bytes cannot be represented safely.
            let untrackedPaths = try untracked.map { change -> String in
                guard let path = change.utf8Path, !path.isEmpty, !path.hasPrefix("/"),
                      !path.split(separator: "/").contains("..") else {
                    throw DeskError("No se puede descartar una ruta nueva que no sea UTF-8 válida.")
                }
                return path
            }
            if !tracked.isEmpty {
                _ = try await run(["restore", "--worktree", "--pathspec-from-file=-", "--pathspec-file-nul"],
                                  directory: repository.path, trusted: true, input: pathInput(tracked))
            }
            for path in untrackedPaths {
                try Task.checkCancellation()
                _ = try await run(["clean", "-f", "-d", "--", path], directory: repository.path, trusted: true)
            }
            return "Cambios pendientes descartados. Los cambios preparados se conservaron."
        case .commit(let message):
            guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, state.files.contains(where: \.staged) else {
                throw DeskError("Prepara archivos e ingresa un mensaje antes de crear el commit.")
            }
            guard !state.files.contains(where: \.conflict) else { throw DeskError("Resuelve los conflictos antes de crear el commit.") }
            return try await run(["commit", "--file=-"], directory: repository.path, trusted: true, input: Data(message.utf8)).text
        case .createBranch(let name):
            try await validateBranch(name, repository: repository)
            return try await run(["branch", "--", name], directory: repository.path, trusted: true).text
        case .checkout(let name):
            try await validateBranch(name, repository: repository)
            return try await run(["switch", "--", name], directory: repository.path, trusted: true).text
        case .deleteBranch(let name):
            try await validateBranch(name, repository: repository)
            return try await run(["branch", "-d", "--", name], directory: repository.path, trusted: true).text
        case .fetch(let remote):
            return try await fetch(repository, remote: remote, profile: profile).text
        case .pull(let remote):
            _ = try await destination(repository, remote: remote, push: false)
            guard !state.upstream.isEmpty else { throw DeskError("No hay upstream. Establécelo al publicar la rama.") }
            let tracking = try await run(["for-each-ref", "--format=%(upstream:remotename)", "refs/heads/" + state.branch], directory: repository.path).text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard tracking == remote else { throw DeskError("Selecciona el remoto del upstream: \(tracking).") }
            _ = try await fetch(repository, remote: remote, profile: profile)
            let current = try await snapshot(repository)
            guard current.head == state.head, current.branch == state.branch, current.upstream == state.upstream else {
                throw DeskError("La rama cambió durante fetch. Pull se detuvo antes de modificarla.")
            }
            return try await run(["merge", "--ff-only", "--no-edit", "--", state.upstream], directory: repository.path, trusted: true).text
        case .push(let remote, let branch, let setUpstream):
            try await validateBranch(branch, repository: repository)
            let url = try await destination(repository, remote: remote, push: true)
            guard ComparisonPair.validOID(state.head), state.branch == branch else { throw DeskError("Solo se publica la rama local activa con HEAD válido.") }
            let result = try await network(["push", "--porcelain", "--", url, state.head + ":refs/heads/" + branch], repository: repository, profile: profile)
            if setUpstream {
                _ = try await run(["config", "branch." + branch + ".remote", remote], directory: repository.path, trusted: true)
                _ = try await run(["config", "branch." + branch + ".merge", "refs/heads/" + branch], directory: repository.path, trusted: true)
            }
            return result.text
        case .restoreRepositoryState(let oid, let message, let remote, let branch):
            guard ComparisonPair.validOID(oid) else { throw DeskError("SHA del commit no válido.") }
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw DeskError("Ingresa un identificador o mensaje antes de restaurar.") }
            guard !state.upstream.isEmpty else { throw DeskError("Configura un upstream antes de restaurar y publicar.") }
            guard state.ahead == 0 else {
                throw DeskError("Hay commits locales sin publicar. Publica o integra antes de restaurar el estado de un commit anterior.")
            }
            guard state.branch == branch else { throw DeskError("Solo se restaura sobre la rama activa.") }
            try await validateBranch(branch, repository: repository)
            let parentBefore = state.head
            guard ComparisonPair.validOID(parentBefore) else { throw DeskError("HEAD actual no válido antes de restaurar.") }
            // DeskService holds the commonGitDir permit throughout this action. Re-read
            // after validation so edits made while the confirmation was open cannot be lost.
            let current = try await snapshot(repository)
            guard current.head == parentBefore, current.branch == branch,
                  current.upstream == state.upstream, current.ahead == 0 else {
                throw DeskError("La rama cambió antes de restaurar. Actualiza y vuelve a revisar.")
            }
            guard !current.files.contains(where: { $0.status != "?" }) else {
                throw DeskError("Hay cambios preparados o pendientes. Consérvalos en un commit o descártalos explícitamente antes de restaurar.")
            }
            try await rejectRestoreCollisions(repository: repository, currentHead: parentBefore, target: oid)
            _ = try await run(["restore", "--source", oid, "--staged", "--worktree", "."], directory: repository.path, trusted: true)
            _ = try await run(["commit", "--file=-"], directory: repository.path, trusted: true, input: Data(trimmed.utf8))
            let head = try await run(["rev-parse", "HEAD"], directory: repository.path, trusted: true).text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ComparisonPair.validOID(head) else { throw DeskError("HEAD no válido tras el commit de restauración.") }
            let newParent = try await run(["rev-parse", head + "^"], directory: repository.path, trusted: true).text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard newParent == parentBefore else {
                throw DeskError("El commit de restauración no quedó encima del HEAD anterior. No se publicará.")
            }
            let url = try await destination(repository, remote: remote, push: true)
            return try await network(["push", "--porcelain", "--", url, head + ":refs/heads/" + branch], repository: repository, profile: profile).text
        }
    }
    /// `git restore --worktree` overwrites an untracked (including ignored) file
    /// when the source tree adds the same path. Preserve those files explicitly.
    private func rejectRestoreCollisions(repository: Repository, currentHead: String, target: String) async throws {
        let additions = try complete(try await run(
            ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--name-only", "--diff-filter=A", "-z", currentHead, target, "--"],
            directory: repository.path, trusted: true))
        guard !additions.isEmpty else { return }
        let untracked = try complete(try await run(["ls-files", "--others", "--directory", "-z"],
                                                   directory: repository.path, trusted: true))
        let paths: [Data] = untracked.split(separator: UInt8(0)).map { Data($0) }
        for record in additions.split(separator: UInt8(0)) {
            let added = Data(record)
            if existingRestorePath(added, in: repository.path)
                || paths.contains(where: { restorePathConflicts(added: added, with: $0) }) {
                throw DeskError("Un archivo local sin seguimiento o ignorado coincide con el commit elegido. Muévelo o guárdalo antes de restaurar.")
            }
        }
    }
    /// Ask the filesystem as well as Git: a case-insensitive or Unicode-normalizing
    /// volume can resolve differently spelled Git paths to the same local file.
    private func existingRestorePath(_ path: Data, in repositoryPath: String) -> Bool {
        var bytes = Data(repositoryPath.utf8)
        bytes.append(47)
        bytes.append(path)
        bytes.append(0)
        var info = stat()
        return bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return true }
            if lstat(base, &info) == 0 { return true }
            return errno != ENOENT
        }
    }
    private func restorePathConflicts(added: Data, with other: Data) -> Bool {
        if added == other { return true }
        if added.starts(with: other) {
            return other.last == 47 || added.dropFirst(other.count).first == 47
        }
        return other.starts(with: added) && other.dropFirst(added.count).first == 47
    }
    private func fetch(_ repository: Repository, remote: String, profile: ConnectionProfile?) async throws -> ProcessResult {
        let url = try await destination(repository, remote: remote, push: false)
        let refspec = "+refs/heads/*:refs/remotes/" + remote + "/*"
        return try await network(["fetch", "--no-prune", "--no-prune-tags", "--no-recurse-submodules", "--", url, refspec], repository: repository, profile: profile)
    }
    private func pathInput(_ paths: [Data]) throws -> Data {
        guard !paths.isEmpty, paths.allSatisfy({ !$0.isEmpty && !$0.contains(0) && !$0.starts(with: Data("/".utf8)) }) else {
            throw DeskError("Selecciona rutas relativas válidas.")
        }
        var data = Data()
        for path in paths { data.append(path); data.append(0) }
        return data
    }
    private func validateBranch(_ name: String, repository: Repository) async throws {
        guard !name.isEmpty, !name.hasPrefix("-") else { throw DeskError("Nombre de rama no válido.") }
        _ = try await run(["check-ref-format", "--branch", name], directory: repository.path)
    }
    public func clone(source: String, destination: String, profile: ConnectionProfile?) async throws -> Repository {
        let normalizedSource = migratedLegacySSHURL(source) ?? source
        try validateRemote(normalizedSource)
        let target = URL(fileURLWithPath: destination).standardizedFileURL.resolvingSymlinksInPath()
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw DeskError("El destino ya existe. Elige una carpeta nueva; no se sobrescriben archivos.")
        }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("EfbyGitDeskClone-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        let context = Repository(path: staging.path, gitDirectory: "", commonDirectory: "", name: "clone", trusted: true)
        _ = try await network(["-c", "core.hooksPath=/dev/null", "clone", "--no-checkout", "--", normalizedSource, target.path], repository: context, profile: profile,
                              environment: ["GIT_CEILING_DIRECTORIES": staging.deletingLastPathComponent().path])
        var repository = try await discover(path: target.path)
        repository.pendingCheckout = true
        return repository
    }
    public func materializeClone(_ repository: Repository) async throws {
        try await mutable(repository)
        let entries = try FileManager.default.contentsOfDirectory(atPath: repository.path)
        guard entries.allSatisfy({ $0 == ".git" }) else { throw DeskError("El clon contiene archivos nuevos. El checkout inicial se detuvo para conservarlos.") }
        let state = try await snapshot(repository)
        guard !state.head.isEmpty else { return }
        _ = try await run(["read-tree", "--reset", "-u", "HEAD"], directory: repository.path, trusted: true)
    }
    public func prepareAmend(_ repository: Repository, message: String, publish: Bool, remote: String,
                             profile: ConnectionProfile?) async throws -> AmendPlan {
        try await mutable(repository)
        let state = try await amendState(repository)
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DeskError("El mensaje no puede estar vacío.") }
        let attributes = try await commitAttributes(repository)
        var url: String?
        var remoteOID: String?
        if publish {
            _ = try await destination(repository, remote: remote, push: false)
            _ = try await fetch(repository, remote: remote, profile: profile)
            url = try await destination(repository, remote: remote, push: true)
            remoteOID = try await remoteTip(repository, url: url!, branch: state.branch, profile: profile)
            guard remoteOID == state.head else { throw DeskError("HEAD no coincide con la punta remota. No se permite reescribir esa rama.") }
        }
        return AmendPlan(repository: repository, oldHead: state.head, tree: attributes[0], parents: attributes[1],
                         author: attributes[2], branch: state.branch, oldMessage: attributes[3], newMessage: message,
                         destination: url, expectedRemote: remoteOID)
    }
    private func amendState(_ repository: Repository) async throws -> RepositorySnapshot {
        let state = try await snapshot(repository)
        guard ComparisonPair.validOID(state.head), !state.branch.isEmpty, state.branch != "(detached)" else {
            throw DeskError("Esta función requiere HEAD de una rama local.")
        }
        guard !state.files.contains(where: { $0.staged || $0.conflict }) else { throw DeskError("Desprepara los archivos y resuelve conflictos antes de editar el mensaje.") }
        for name in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer"] {
            let location = try await run(["rev-parse", "--git-path", name], directory: repository.path).text.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = location.hasPrefix("/") ? location : repository.path + "/" + location
            if FileManager.default.fileExists(atPath: path) { throw DeskError("Hay una integración Git en curso. Complétala antes de editar HEAD.") }
        }
        return state
    }
    private func commitAttributes(_ repository: Repository) async throws -> [String] {
        let data = try await run(["show", "-s", "--format=%T%x00%P%x00%an <%ae> %at %ai%x00%B", "HEAD"], directory: repository.path).output
        let fields = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard fields.count == 4 else { throw DeskError("No se pudieron verificar los metadatos de HEAD.") }
        return fields
    }
    private func remoteTip(_ repository: Repository, url: String, branch: String, profile: ConnectionProfile?) async throws -> String {
        try validateRemote(url)
        let result = try await network(["ls-remote", "--exit-code", "--", url, "refs/heads/" + branch], repository: repository, profile: profile, timeout: 10)
        let lines = result.text.split(separator: "\n")
        guard lines.count == 1, let oid = lines[0].split(separator: "\t").first, ComparisonPair.validOID(String(oid)) else {
            throw DeskError("La punta remota no se pudo verificar.")
        }
        return String(oid)
    }
    public func executeAmend(_ plan: AmendPlan, profile: ConnectionProfile?) async throws -> String {
        try await mutable(plan.repository)
        guard Date.now.timeIntervalSince(plan.created) < 60 else { throw DeskError("El plan de edición expiró.") }
        let state = try await amendState(plan.repository)
        let attributes = try await commitAttributes(plan.repository)
        guard state.head == plan.oldHead, state.branch == plan.branch, attributes[0] == plan.tree,
              attributes[1] == plan.parents, attributes[2] == plan.author else { throw DeskError("HEAD cambió. El plan quedó invalidado.") }
        if let url = plan.destination, let expected = plan.expectedRemote {
            guard try await remoteTip(plan.repository, url: url, branch: plan.branch, profile: profile) == expected else {
                throw DeskError("El remoto avanzó. El plan quedó invalidado.")
            }
        }
        _ = try await run(["update-ref", plan.recoveryReference, plan.oldHead, String(repeating: "0", count: plan.oldHead.count)], directory: plan.repository.path, trusted: true)
        let result = try await run(["commit", "--amend", "--only", "--file=-"], directory: plan.repository.path, trusted: true, input: Data(plan.newMessage.utf8))
        let after = try await amendState(plan.repository)
        let newAttributes = try await commitAttributes(plan.repository)
        guard newAttributes[0] == plan.tree, newAttributes[1] == plan.parents, newAttributes[2] == plan.author,
              after.branch == plan.branch, after.head != plan.oldHead else {
            throw DeskError("La edición produjo un estado inesperado. No se publicó; recuperación: " + plan.recoveryReference)
        }
        if let url = plan.destination, let expected = plan.expectedRemote {
            do {
                _ = try await network(["push", "--porcelain", "--force-with-lease=refs/heads/\(plan.branch):\(expected)",
                                      "--", url, after.head + ":refs/heads/" + plan.branch], repository: plan.repository, profile: profile)
                guard try await remoteTip(plan.repository, url: url, branch: plan.branch, profile: profile) == after.head else {
                    throw DeskError("No se pudo verificar la publicación.")
                }
            } catch {
                let publicationError = error
                let observed = try? await Task.detached {
                    try await self.remoteTip(plan.repository, url: url, branch: plan.branch, profile: profile)
                }.value
                if observed == after.head {
                    return result.text + "\nPublicación verificada tras una interrupción. Recuperación: " + plan.recoveryReference
                }
                throw DeskError("El mensaje se editó localmente, pero la publicación requiere revisión. Recuperación: \(plan.recoveryReference)\n\(publicationError.localizedDescription)")
            }
        }
        return result.text + "\nRecuperación conservada: " + plan.recoveryReference
    }
}
