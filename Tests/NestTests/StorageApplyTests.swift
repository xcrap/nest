import Foundation
import NestLib

@MainActor
enum StorageApplyTests {
    static func runAll() async -> (passed: Int, failed: Int) {
        var passed = 0, failed = 0
        func check(_ condition: Bool, _ message: String) {
            if condition { passed += 1 }
            else { failed += 1; print("  FAIL: \(message)") }
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("nest-storage-apply-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        do {
            for file in StoreFile.allCases {
                let directory = root.appendingPathComponent(file.rawValue)
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let corrupt = Data("{broken".utf8)
                try corrupt.write(to: directory.appendingPathComponent(file.fileName))
                var settings = AppSettings(caddyConfigDirectory: directory.appendingPathComponent("caddy").path)
                settings.runtimePaths.frankenphpBinary = directory.appendingPathComponent("missing-frankenphp").path
                settings.cloudflareSettings = CloudflareSettings(zoneId: "zone", accountId: "account", tunnelId: "id",
                    tunnelName: "fixture", tunnelDomain: "id.cfargotunnel.com",
                    configPath: directory.appendingPathComponent("tunnel.yml").path,
                    credentialsFilePath: directory.appendingPathComponent("credentials.json").path)
                let store = SiteStore(dataDirectory: directory, defaults: settings, runOneTimeMigrations: false,
                                      credentialStore: MemoryCredentialStore(token: "fixture-token"))
                check(store.saveError(file) == nil, "unreadable \(file.fileName) reproduces a read failure without a save failure")
                var publications = 0
                let controller = ProcessController(applyTunnel: { _, _, _, _, _, _ in publications += 1; return "Applied" })
                controller.markTunnelsPending(store: store)
                store.settings.runtimePaths.cloudflaredLog = directory.appendingPathComponent("new.log").path
                controller.markTunnelsPending(store: store, automaticallyApply: true)
                controller.applyTunnels(store: store, push: true, start: true)
                await Task.yield()
                check(publications == 0 && !controller.isServiceBusy("Cloudflared"), "unreadable \(file.fileName) blocks automatic and manual publication/start")
                check(controller.cloudflaredError?.contains(file.fileName) == true, "blocked publication identifies \(file.fileName)")
                if file == .sites || file == .projects || file == .settings {
                    controller.markCaddyPending(store: store)
                    controller.applyCaddy(store: store)
                    controller.startFrankenPHP(store: store)
                    await Task.yield()
                    check(controller.frankenphpError?.contains(file.fileName) == true && !controller.caddyApplyState.isBusy,
                          "unreadable \(file.fileName) blocks Caddy Apply and Start")
                    check(!fm.fileExists(atPath: settings.caddyConfigDirectory), "blocked Caddy operation writes no config files")
                } else {
                    check(store.caddyConfigurationError == nil, "unreadable \(file.fileName) does not block independent Caddy work")
                }
                check(try Data(contentsOf: directory.appendingPathComponent(file.fileName)) == corrupt, "publication leaves unreadable storage untouched")
            }

            // A genuinely empty store is valid: deleting the last route must still publish.
            let empty = SiteStore(dataDirectory: root.appendingPathComponent("empty"), defaults: AppSettings(), runOneTimeMigrations: false)
            var publishedCounts: [Int] = []
            let controller = ProcessController(applyTunnel: { _, routes, _, _, _, _ in publishedCounts.append(routes.count); return "Applied" })
            controller.applyTunnels(store: empty, push: true)
            for _ in 0..<100 where controller.isServiceBusy("Cloudflared") { try? await Task.sleep(for: .milliseconds(5)) }
            check(publishedCounts == [0], "a readable empty store can publish removal of the last route")
        } catch { check(false, "storage apply fixtures: \(error)") }

        let defaults = AppSettings(runtimePaths: RuntimePaths(frankenphpBinary: "/fixture/frankenphp"),
                                   hasDetectedRuntimePaths: true)
        func openStore(_ directory: URL, readOnly: Bool = false) -> SiteStore {
            SiteStore(dataDirectory: directory, defaults: defaults, runOneTimeMigrations: false,
                      credentialStore: MemoryCredentialStore(), readOnly: readOnly)
        }
        let renderer = TunnelConfigRenderer(settings: defaults.cloudflareSettings)
        do {
            let directory = root.appendingPathComponent("owners")
            let store = openStore(directory)
            var project = store.addProject(name: "Portal", hostname: "app.example.com", directory: directory.path, port: 3000, command: "")
            let imported = AppProject(id: "imported", name: "Imported", hostname: "other.example.com", directory: "/different", port: 3000, command: "", localDomain: "other.test")
            let summary = store.applyMindImport(.init(sourceDirectory: directory, cloudflareSettings: defaults.cloudflareSettings,
                                                       projects: [imported], tunnelRoutes: [], warnings: []))
            check(summary.importedProjects == 0 && summary.message.contains("Portal") && openStore(directory).appProjects.count == 1,
                  "imports cannot replace a saved port with another project")
            let linked = TunnelRoute(kind: .app, subdomain: "public", publicDomain: "example.com", localDomain: project.hostname,
                                     originPort: 3000, linkedProjectID: project.id, linkMode: .linked)
            let manual = TunnelRoute(kind: .app, subdomain: "app", publicDomain: "example.com", localDomain: "manual.example.com",
                                     originPort: 9999, linkMode: .manual)
            check(store.replaceTunnelRoutes([linked, manual]), "both kinds of routes saved")
            project.port = 4123
            check(store.updateProject(project), "linked project port changed")
            let reopened = openStore(directory)
            let active = renderer.resolvedRoutes(routes: reopened.tunnelRoutes, sites: [], projects: reopened.appProjects)
            check(active.first(where: { $0.hostname == linked.publicHostname })?.service == "http://localhost:4123", "linked origin follows project")
            check(active.first(where: { $0.hostname == manual.publicHostname })?.httpHostHeader == manual.localDomain,
                  "explicit manual origin survives a matching project hostname")
            check(reopened.deleteProject(id: project.id), "remove project")
            _ = reopened.addProject(name: "Other", hostname: project.hostname, directory: directory.path, port: 3000, command: "")
            let final = openStore(directory)
            check(final.tunnelRoute(forHostname: linked.publicHostname)?.active == false, "deleting an owner disables its public hostname durably")
            let routes = renderer.resolvedRoutes(routes: final.tunnelRoutes, sites: [], projects: final.appProjects)
            check(routes.count == 1 && routes.first?.service == "http://localhost:9999", "reusing the old port cannot reconnect the removed route")
        }

        do {
            let directory = root.appendingPathComponent("rename")
            let store = openStore(directory)
            var site = store.addSite(name: "Shop", domain: "shop.test", rootPath: directory.path, documentRoot: ".")
            let route = TunnelRoute(kind: .php, subdomain: "shop", publicDomain: "example.com", localDomain: site.domain,
                                    originPort: 443, linkedSiteDomain: site.domain, linkMode: .linked)
            check(store.addTunnelRoute(route), "saved linked site route")
            let sites = directory.appendingPathComponent("sites.json")
            let tunnels = directory.appendingPathComponent("tunnels.json")
            let saved = directory.appendingPathComponent("saved.json")
            let original = try Data(contentsOf: sites)
            site.domain = "new.test"
            for blocked in [sites, tunnels] {
                try fm.moveItem(at: blocked, to: saved)
                try fm.createDirectory(at: blocked, withIntermediateDirectories: false)
                check(!store.updateSite(site), "rename fails if \(blocked.lastPathComponent) cannot be saved")
                check(store.sites.first?.domain == "shop.test" && store.tunnelRoutes.first?.localDomain == "shop.test", "rename failure keeps both models")
                try fm.removeItem(at: blocked)
                try fm.moveItem(at: saved, to: blocked)
                check(try Data(contentsOf: sites) == original, "site bytes survive failed rename")
                check(openStore(directory).tunnelRoutes.first?.linkedSiteDomain == "shop.test", "original link survives reopening")
            }
            check(store.updateSite(site) && store.tunnelConfigurationError == nil, "successful retry clears failed save")
            check(openStore(directory).tunnelRoutes.first?.localDomain == "new.test", "renamed host header persists")
            check(store.deleteSite(id: site.id) && openStore(directory).tunnelRoutes.first?.active == false, "deleted site disables its tunnel")
        } catch { check(false, "linked rename fixtures: \(error)") }

        do {
            let directory = root.appendingPathComponent("partial")
            let valid = openStore(directory)
            _ = valid.addSite(name: "Shop", domain: "shop.test", rootPath: directory.path, documentRoot: ".")
            let route = #"{"kind":"php","subdomain":"public","publicDomain":"example.com","localDomain":"shop.test"}"#
            let partial = Data("[\(route),{}]".utf8)
            let tunnels = directory.appendingPathComponent("tunnels.json")
            try partial.write(to: tunnels)
            let names = try fm.contentsOfDirectory(atPath: directory.path).sorted()
            let diagnostic = openStore(directory, readOnly: true)
            check(diagnostic.tunnelConfigurationError != nil, "diagnostics identify partial input")
            check(try fm.contentsOfDirectory(atPath: directory.path).sorted() == names, "diagnostics do not even add backups")
            let store = openStore(directory)
            check(store.skippedRecords[.tunnelRoutes] == [2] && store.tunnelRoutes.count == 1, "reports the invalid position, counting from one")
            check(!store.replaceTunnelRoutes([]) && store.caddyConfigurationError == nil, "protect partial tunnel input without blocking Caddy")
            var calls = 0
            let controller = ProcessController(applyTunnel: { _, _, _, _, _, _ in calls += 1; return "unexpected" })
            controller.applyTunnels(store: store, push: true)
            await Task.yield()
            check(calls == 0 && controller.cloudflaredError?.contains("tunnels.json") == true, "partial input cannot be published")
            check(openStore(directory).skippedRecords[.tunnelRoutes] == [2], "partial status persists on reopen")
            check(try Data(contentsOf: tunnels) == partial, "no automatic link rewrite of incomplete data")
            let backup = store.storageBackups[.tunnelRoutes]
            try Data("[]".utf8).write(to: tunnels)
            do { try store.recoverRecords(.tunnelRoutes); check(false, "must not overwrite an external repair") }
            catch { check(try Data(contentsOf: tunnels) == Data("[]".utf8), "respects external repair") }
            try partial.write(to: tunnels)
            try store.recoverRecords(.tunnelRoutes)
            check(store.tunnelConfigurationError == nil && openStore(directory).tunnelRoutes.first?.linkedSiteDomain == "shop.test", "explicitly accepting the subset unlocks link reconciliation")
            check(try backup.map { try Data(contentsOf: $0) } == partial, "recovery retains an untouched original")
            let good = directory.appendingPathComponent("good.json")
            try fm.copyItem(at: tunnels, to: good)
            try Data("{".utf8).write(to: tunnels)
            let damaged = openStore(directory)
            do { try damaged.recoverRecords(.tunnelRoutes, from: tunnels); check(false, "must reject unreadable replacement") }
            catch { check(damaged.unreadableFiles.contains(.tunnelRoutes), "failed restore leaves protection in place") }
            try damaged.recoverRecords(.tunnelRoutes, from: good)
            check(damaged.tunnelConfigurationError == nil && openStore(directory).tunnelRoutes.count == 1, "complete backup restores unreadable input")
        } catch { check(false, "partial restore fixtures: \(error)") }

        do {
            var hooks = ProcessController.SystemHooks()
            var states = [Bool]()
            var probes = 0
            hooks.isCaddyRunning = { probes += 1; return true }
            hooks.applyCaddy = { _, _, _, running in states.append(running); return "Done" }
            let controller = ProcessController(hooks: hooks)
            controller.applyCaddy(settings: defaults, sites: [], projects: [])
            for _ in 0..<100 where states.isEmpty { await Task.yield() }
            controller.applyCaddy(settings: defaults, sites: [], projects: [])
            await Task.yield()
            check(states == [true] && probes == 1 && controller.frankenphpRunning,
                  "the first automatic edit detects an already running server, then skips identical input")
            controller.applyCaddy(settings: defaults, sites: [], projects: [], force: true)
            for _ in 0..<100 where states.count < 2 { await Task.yield() }
            check(states == [true, true] && probes == 2 && controller.frankenphpRunning, "Apply rechecks and reloads an unchanged configuration")
        }

        // Saving unchanged content keeps the backup of the real previous version.
        do {
            let file = root.appendingPathComponent("editor/editable.conf").path
            try fm.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try "v1".write(toFile: file, atomically: true, encoding: .utf8)
            let backup = ConfigurationService.backupPath(for: file)
            check(backup.hasPrefix(root.path + "/"), "fixture backup stays inside the temporary directory")
            let service = ConfigurationService(command: { _, _ in .init(status: 0, output: "") }, reload: { _ in })
            var applies = 0
            try await service.save(content: "v2", path: file, apply: { _ in applies += 1 })
            try await service.save(content: "v2", path: file, apply: { _ in applies += 1 })
            check(try String(contentsOfFile: backup, encoding: .utf8) == "v1", "saving unchanged content keeps the previous version as the backup")
            check(applies == 2, "saving unchanged content still applies it")
            do {
                try await service.save(content: "v2", path: file, apply: { _ in throw ConfigurationFailure("rejected") })
                check(false, "a rejected apply of unchanged content still throws")
            } catch {
                check(try String(contentsOfFile: file, encoding: .utf8) == "v2", "a rejected apply of unchanged content leaves the file")
            }
        } catch { check(false, "unchanged save fixtures: \(error)") }

        // The first backup survives every later change, including for people upgrading.
        do {
            let file = root.appendingPathComponent("first/editable.conf").path
            try fm.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let service = ConfigurationService(command: { _, _ in .init(status: 0, output: "") }, reload: { _ in })
            let first = ConfigurationService.firstBackupPath(for: file), previous = ConfigurationService.backupPath(for: file)
            func text(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }
            check(first != previous && first.hasPrefix(root.path + "/"), "the first backup has its own file")
            try await service.save(content: "created", path: file)
            check(!fm.fileExists(atPath: first), "a new file has nothing to back up")
            try "mine".write(toFile: file, atomically: true, encoding: .utf8)
            for version in ["v1", "v2", "v3"] { try await service.save(content: version, path: file) }
            check(try text(first) == "mine" && text(previous) == "v2", "later changes keep the original and the previous version")
            try fm.removeItem(atPath: first)
            try await service.save(content: "v4", path: file)
            check(try text(first) == "v2" && text(previous) == "v3", "an older version's only backup becomes the first backup")

            let documents = ConfigDocumentStore()
            documents.load(path: file)
            documents.restoreBackup(path: file, first: true)
            check(documents.drafts[file]?.content == "v2" && documents.drafts[file]?.dirty == true, "the first backup loads as an unsaved draft")
            documents.restoreBackup(path: file)
            check(try documents.drafts[file]?.content == "v3" && text(file) == "v4", "restoring never writes by itself")
        } catch { check(false, "first backup fixtures: \(error)") }

        // Saving through a link into a dotfiles folder keeps the link.
        do {
            let service = ConfigurationService(command: { _, _ in .init(status: 0, output: "") }, reload: { _ in })
            let config = root.appendingPathComponent("linked/etc"), dotfiles = root.appendingPathComponent("linked/dotfiles")
            for folder in [config, dotfiles] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
            func isLink(_ path: String) -> Bool { (try? fm.destinationOfSymbolicLink(atPath: path)) != nil }
            func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

            let target = dotfiles.appendingPathComponent("php.ini"), link = config.appendingPathComponent("php.ini").path
            try "old".write(to: target, atomically: true, encoding: .utf8)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: "../dotfiles/php.ini")
            try await service.save(content: "new", path: link)
            check(try isLink(link) && text(target) == "new", "saving writes through a relative link")
            check(try String(contentsOfFile: ConfigurationService.firstBackupPath(for: link), encoding: .utf8) == "old", "a linked file is backed up")
            do {
                try await service.save(content: "bad", path: link, apply: { _ in throw ConfigurationFailure("rejected") })
                check(false, "a rejected apply through a link throws")
            } catch { check(try isLink(link) && text(target) == "new", "a rejected apply restores the linked file") }

            let chained = config.appendingPathComponent("chained.ini").path
            try fm.createSymbolicLink(atPath: chained, withDestinationPath: link)
            try await service.save(content: "chain", path: chained)
            check(try isLink(chained) && isLink(link) && text(target) == "chain", "a chain of links stays intact")

            let linkedFolder = root.appendingPathComponent("linked/folder").path
            try fm.createSymbolicLink(atPath: linkedFolder, withDestinationPath: config.path)
            try await service.save(content: "folder", path: linkedFolder + "/php.ini")
            check(try isLink(linkedFolder) && isLink(link) && text(target) == "folder", "a link inside a linked folder resolves from its real folder")

            let created = dotfiles.appendingPathComponent("created.ini"), dangling = config.appendingPathComponent("created.ini").path
            try fm.createSymbolicLink(atPath: dangling, withDestinationPath: created.path)
            do {
                try await service.save(content: "x", path: dangling, apply: { _ in throw ConfigurationFailure("rejected") })
                check(false, "a rejected first save through a link throws")
            } catch { check(isLink(dangling) && !fm.fileExists(atPath: created.path), "undoing a first save keeps the link") }
            try await service.save(content: "first", path: dangling)
            check(try isLink(dangling) && text(created) == "first", "a link to a file that does not exist yet creates it")

            let lost = config.appendingPathComponent("security.conf").path
            try fm.createSymbolicLink(atPath: lost, withDestinationPath: root.appendingPathComponent("unmounted/security.conf").path)
            do { try ConfigRenderer(configDirectory: config.path, frankenphpLogPath: "").writeSupportFiles(); check(false, "a link into a missing folder is reported") }
            catch { check(isLink(lost) && error.localizedDescription.contains("does not exist"), "a link into a missing folder is left alone") }

            try fm.removeItem(atPath: lost)
            let caddyfile = dotfiles.appendingPathComponent("Caddyfile"), renderer = ConfigRenderer(configDirectory: config.path, frankenphpLogPath: "")
            try "mine".write(to: caddyfile, atomically: true, encoding: .utf8)
            try fm.createSymbolicLink(atPath: renderer.caddyfilePath, withDestinationPath: caddyfile.path)
            var settings = AppSettings(caddyConfigDirectory: config.path)
            settings.runtimePaths.frankenphpBinary = "/test/frankenphp"
            _ = try await service.applyCaddy(settings: settings, sites: [], projects: [], running: false)
            _ = try await service.applyCaddy(settings: settings, sites: [Site(name: "A", domain: "a.test", rootPath: "/work/a", status: .running)], projects: [], running: false)
            check(try isLink(renderer.caddyfilePath) && text(caddyfile).contains("a.test"), "a linked Caddyfile stays linked")
            check(try String(contentsOfFile: ConfigurationService.firstBackupPath(for: renderer.caddyfilePath), encoding: .utf8) == "mine",
                  "the user's own Caddyfile survives a second change")
        } catch { check(false, "linked file fixtures: \(error)") }

        // Staged validation redirects only the exact live support paths.
        do {
            let config = root.appendingPathComponent("etc").path
            let renderer = ConfigRenderer(configDirectory: config, frankenphpLogPath: "")
            try renderer.writeAll(sites: [], projects: [])
            let sibling = config + "2/extra.caddy"
            try fm.createDirectory(atPath: config + "2", withIntermediateDirectories: true)
            try "# sibling".write(toFile: sibling, atomically: true, encoding: .utf8)
            try "# other".write(toFile: config + "/other.caddy", atomically: true, encoding: .utf8)
            let override = config + "/overrides/custom.caddy"
            try "# old".write(toFile: override, atomically: true, encoding: .utf8)
            let edited = "import \(config)/other.caddy\nimport \(sibling)\nimport \(config)/snippets/php-app\n"
            var validated = "", stagedOverride = ""
            let service = ConfigurationService(command: { _, arguments in
                validated = (try? String(contentsOfFile: arguments[2], encoding: .utf8)) ?? ""
                // The staging directory is the one the validated Caddyfile imports overrides from.
                if let line = validated.split(separator: "\n").first(where: { $0.contains("/overrides/*.caddy") }),
                   let start = line.firstIndex(of: "\""), let end = line.lastIndex(of: "\""), start < end {
                    let stagedDirectory = String(line[line.index(after: start)..<end]).replacingOccurrences(of: "/overrides/*.caddy", with: "")
                    stagedOverride = (try? String(contentsOfFile: stagedDirectory + "/overrides/custom.caddy", encoding: .utf8)) ?? ""
                }
                return .init(status: 0, output: "")
            })
            var settings = AppSettings(caddyConfigDirectory: config)
            settings.runtimePaths.frankenphpBinary = "/test/frankenphp"
            _ = try await service.saveCaddySupport(content: edited, path: override, settings: settings, running: false)
            check(!validated.isEmpty && !validated.contains("\"\(config)/snippets/*\"") && !validated.contains("\"\(config)/overrides/"),
                  "validation imports staged snippets and overrides")
            check(stagedOverride.contains("import \(config)/other.caddy\n"), "other files in the config directory stay live")
            check(stagedOverride.contains("import \(sibling)\n"), "a sibling directory sharing the prefix is not rewritten")
            check(!stagedOverride.isEmpty && !stagedOverride.contains("import \(config)/snippets/"), "the staged snippets directory is used")
            check(try String(contentsOfFile: override, encoding: .utf8) == edited, "a validated support file is saved")
            settings.caddyConfigDirectory = config + "/"
            let existing = renderer.render(sites: [], projects: []).replacingOccurrences(
                of: config + "/overrides/", with: config + "//overrides/")
            try existing.write(toFile: renderer.caddyfilePath, atomically: true, encoding: .utf8)
            stagedOverride = ""
            _ = try await service.saveCaddySupport(content: "# new draft", path: settings.caddyConfigDirectory + "/overrides/custom.caddy",
                                                   settings: settings, running: false)
            check(stagedOverride == "# new draft", "a trailing config slash still validates the draft instead of the previous override")
        } catch { check(false, "staged validation fixtures: \(error)") }

        // Staging must never write through a directory symlink, including on rejected drafts.
        for (folder, filename) in [("overrides", "custom.caddy"), ("snippets", "php-app")] {
            do {
                let config = root.appendingPathComponent("linked-\(folder)")
                let linked = config.appendingPathComponent(folder)
                let destination = root.appendingPathComponent("real-\(folder)")
                try fm.createDirectory(at: config, withIntermediateDirectories: true)
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                try fm.createSymbolicLink(at: linked, withDestinationURL: destination)
                let renderer = ConfigRenderer(configDirectory: config.path, frankenphpLogPath: "")
                try renderer.writeAll(sites: [], projects: [])
                let settings = AppSettings(runtimePaths: defaults.runtimePaths, caddyConfigDirectory: config.path)
                let file = destination.appendingPathComponent(filename)
                let path = linked.appendingPathComponent(filename).path
                let backup = URL(fileURLWithPath: ConfigurationService.backupPath(for: path))
                try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("previous".utf8).write(to: backup)
                try Data("original".utf8).write(to: file)
                var duringValidation: Data?
                let service = ConfigurationService(command: { _, _ in
                    duringValidation = try? Data(contentsOf: file)
                    return .init(status: 1, output: "rejected")
                })
                do {
                    _ = try await service.saveCaddySupport(content: "invalid", path: path, settings: settings,
                                                           running: false, baseline: .init("original"))
                    check(false, "rejected draft in linked \(folder) must throw")
                } catch {
                    check(duringValidation == Data("original".utf8), "linked \(folder) is untouched during validation")
                    check(try Data(contentsOf: file) == Data("original".utf8), "rejection leaves linked \(filename) intact")
                    check(try Data(contentsOf: backup) == Data("previous".utf8), "rejection keeps prior backup for \(filename)")
                }
            } catch { check(false, "linked \(folder) fixtures: \(error)") }
        }

        // Proxy-only configurations never import php-app. A validation-only host must
        // exercise the edited file without being written or reloaded.
        for relative in ["security.conf", "snippets/php-app"] {
            do {
                let config = root.appendingPathComponent("dormant")
                let renderer = ConfigRenderer(configDirectory: config.path, frankenphpLogPath: "")
                let project = AppProject(name: "App", hostname: "app.example.com", directory: root.path,
                                         port: 3900, localDomain: "app.test")
                try renderer.writeAll(sites: [], projects: [project])
                let active = try String(contentsOfFile: renderer.caddyfilePath, encoding: .utf8)
                let settings = AppSettings(runtimePaths: defaults.runtimePaths, caddyConfigDirectory: config.path)
                let path = config.appendingPathComponent(relative).path
                let original = try String(contentsOfFile: path, encoding: .utf8)
                var candidate = "", reloaded = ""
                var reject = true
                let validator = ConfigurationService(command: { _, arguments in
                    candidate = (try? String(contentsOfFile: arguments[2], encoding: .utf8)) ?? ""
                    let exercised = candidate.contains("import php-app ")
                    return .init(status: reject && exercised ? 1 : 0, output: "invalid support file")
                }, reload: { reloaded = $0 })
                do {
                    _ = try await validator.saveCaddySupport(content: "bad", path: path, settings: settings, running: true)
                    check(false, "invalid dormant \(relative) must be rejected")
                } catch {
                    check(candidate.contains("nest-validation-") && reloaded.isEmpty, "only the validator receives the probe for \(relative)")
                    check(try String(contentsOfFile: path, encoding: .utf8) == original, "invalid \(relative) stays out of the config")
                }
                reject = false
                _ = try await validator.saveCaddySupport(content: original + "\n", path: path, settings: settings, running: true)
                check(try String(contentsOfFile: renderer.caddyfilePath, encoding: .utf8) == active && reloaded == active,
                      "saving \(relative) keeps the probe out of disk and reload content")
                if relative == "security.conf" {
                    let site = Site(name: "App", domain: "php.test", rootPath: config.path, documentRoot: ".", status: .running)
                    try renderer.writeAll(sites: [site], projects: [])
                    _ = try await validator.saveCaddySupport(content: original, path: path, settings: settings, running: false)
                    check(!candidate.contains("nest-validation-") && candidate.contains("import php-app "),
                          "enabled sites exercise security.conf in their own matcher context")
                    try "(php-app) {\n {args[0]} {\n respond 200\n }\n}".write(
                        to: config.appendingPathComponent("snippets/php-app"), atomically: true, encoding: .utf8)
                    _ = try await validator.saveCaddySupport(content: original, path: path, settings: settings, running: false)
                    check(candidate.contains("nest-validation-") && candidate.contains("/security.conf\"") && !candidate.contains(path),
                          "a template without a security import falls back to a standalone staged check")
                    try renderer.phpAppSnippet.write(to: config.appendingPathComponent("snippets/php-app"), atomically: true, encoding: .utf8)
                }
            } catch { check(false, "dormant \(relative) fixtures: \(error)") }
        }

        do {
            let config = root.appendingPathComponent("etc")
            let path = config.appendingPathComponent("overrides/custom.caddy").path
            let before = try String(contentsOfFile: path, encoding: .utf8)
            let settings = AppSettings(runtimePaths: defaults.runtimePaths, caddyConfigDirectory: config.path)
            let validator = ConfigurationService(command: { _, _ in
                try? "external".write(toFile: path, atomically: true, encoding: .utf8)
                return .init(status: 0, output: "")
            }, reload: { _ in })
            do {
                _ = try await validator.saveCaddySupport(content: "draft", path: path, settings: settings, running: false, baseline: .init(before))
                check(false, "a concurrent edit during validation must stop the save")
            } catch {
                check(try String(contentsOfFile: path, encoding: .utf8) == "external", "validation never overwrites a concurrent edit")
            }
            do {
                try await validator.save(content: "new", path: path, baseline: .init("external"), apply: { _ in
                    try "concurrent".write(toFile: path, atomically: true, encoding: .utf8)
                    throw ConfigurationFailure("rejected")
                })
                check(false, "a failed reload must surface")
            } catch {
                check(try String(contentsOfFile: path, encoding: .utf8) == "concurrent", "rollback never overwrites a later edit")
            }
            let yaml = config.appendingPathComponent("tunnel.yml").path
            try "old".write(toFile: yaml, atomically: true, encoding: .utf8)
            var local = settings
            local.cloudflareSettings = CloudflareSettings(tunnelName: "new", configPath: yaml, credentialsFilePath: config.appendingPathComponent("creds.json").path)
            let service = ConfigurationService(command: { _, _ in .init(status: 0, output: "") }, reload: { _ in })
            var coldStarts = 0
            do {
                _ = try await service.applyTunnel(settings: local, routes: [], sites: [], projects: [], running: true, push: false,
                    restart: { coldStarts += 1; throw ConfigurationFailure("failed start") })
                check(false, "connector failure should surface")
            } catch {
                check(coldStarts == 1, "a failed start never retries the rejected launch arguments as recovery")
            }
            var steps = [String]()
            do {
                _ = try await service.applyTunnel(settings: local, routes: [], sites: [], projects: [], running: true, push: true,
                    restart: { steps.append("restart"); throw ConfigurationFailure("failed start") },
                    recoverConnector: { steps.append(try String(contentsOfFile: yaml, encoding: .utf8)) },
                    pushConfiguration: { steps.append("publish") })
                check(false, "failed connector start must surface")
            } catch {
                check(steps == ["restart", "old"], "restores the YAML before recovering the connector, with no publication")
            }
        } catch { check(false, "configuration recovery fixtures: \(error)") }
        return (passed, failed)
    }
}
