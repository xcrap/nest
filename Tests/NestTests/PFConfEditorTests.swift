import Foundation
import NestPFCore

/// The root helper's /etc/pf.conf edits, tested on strings only.
enum PFConfEditorTests {
    static func runAll() -> (passed: Int, failed: Int) {
        var passed = 0, failed = 0
        func check(_ condition: Bool, _ message: String) {
            if condition { passed += 1 } else { failed += 1; print("  FAIL: \(message)") }
        }
        func inserted(_ content: String) -> String? { try? PFConfEditor.insertingManagedBlock(into: content) }
        func removed(_ content: String) -> String? { try? PFConfEditor.removingManagedBlock(from: content) }
        func refused(_ content: String) -> Bool {
            do { _ = try PFConfEditor.insertingManagedBlock(into: content); return false }
            catch { return error is PFConfEditor.UnbalancedMarkers }
        }

        // macOS's stock /etc/pf.conf (comments trimmed).
        let stock = """
        #
        # com.apple anchor point
        #
        scrub-anchor "com.apple/*"
        nat-anchor "com.apple/*"
        rdr-anchor "com.apple/*"
        dummynet-anchor "com.apple/*"
        anchor "com.apple/*"
        load anchor "com.apple" from "/etc/pf.anchors/com.apple"

        """
        let block = [
            "# BEGIN NEST PF ANCHOR",
            "rdr-anchor \"app.nest\"",
            "load anchor \"app.nest\" from \"/etc/pf.anchors/app.nest\"",
            "# END NEST PF ANCHOR",
        ]

        check(PFConfEditor.managedBlock == block.joined(separator: "\n"), "the managed block keeps its exact text")
        check(PFConfEditor.anchorContents == "rdr pass on lo0 inet proto tcp from any to any port 80 -> 127.0.0.1 port 8080\nrdr pass on lo0 inet proto tcp from any to any port 443 -> 127.0.0.1 port 8443\n",
              "the anchor rules keep their exact text")

        guard let once = inserted(stock) else { check(false, "inserting into the stock pf.conf succeeds"); return (passed, failed) }
        check(inserted(once) == once, "inserting twice equals inserting once")
        let lines = once.components(separatedBy: "\n")
        if let start = lines.firstIndex(of: block[0]), let apple = lines.firstIndex(of: "rdr-anchor \"com.apple/*\"") {
            check(Array(lines[start..<start + block.count]) == block, "the block is inserted whole")
            check(start + block.count == apple, "the block goes directly before Apple's rdr-anchor")
            check(lines.firstIndex(of: "scrub-anchor \"com.apple/*\"")! < start, "the block stays after scrub-anchor")
        } else {
            check(false, "the block and Apple's rdr-anchor are present")
        }
        check(once.hasSuffix("\n") && !once.hasSuffix("\n\n"), "the trailing newline is preserved")
        check(inserted("pass all") == "pass all\n" + block.joined(separator: "\n"), "a file without anchors gets the block appended")
        check(removed(once) == stock, "removing the block restores the original file")
        check(removed(stock) == stock, "removing from a file without the block changes nothing")

        // Stray Nest lines outside the markers are dropped, then the block is added once.
        let stray = stock.replacingOccurrences(of: "\nanchor \"com.apple/*\"\n", with: "\nanchor \"com.apple/*\"\n\(block[1])\n\(block[2])\n")
        check(stray != stock && removed(stray) == stock, "stray anchor lines are removed")
        check(inserted(stray) == once, "stray anchor lines are replaced by a single managed block")
        let indented = stock + "  \(block[1])  \n"
        check(removed(indented) == stock, "indented stray lines are recognized")

        // Unbalanced or tampered markers are refused instead of guessed at.
        check(refused(stock + block[0] + "\n" + block[1] + "\n"), "a start marker without an end marker is refused")
        check(refused(stock + block[3] + "\n"), "an end marker without a start marker is refused")
        check(refused(stock + block[0] + "\n" + block[0] + "\n" + block[3] + "\n"), "a nested start marker is refused")
        check(refused(stock + block[0] + "\npass in all\n" + block[3] + "\n"), "a foreign rule inside the markers is refused")
        check(PFConfEditor.UnbalancedMarkers().description == "/etc/pf.conf has unbalanced Nest markers; refusing to edit it",
              "the refusal message is unchanged")

        check(PFConfEditor.isEnabled(statusInfo: "Status: Enabled for 0 days 01:02:03           Debug: Urgent\n\nState Table"),
              "an enabled PF is recognized")
        check(!PFConfEditor.isEnabled(statusInfo: "Status: Disabled for 0 days 00:00:00           Debug: Urgent\n"),
              "a disabled PF is recognized")
        check(!PFConfEditor.isEnabled(statusInfo: ""), "unknown status is treated as disabled")

        // Only Nest's anchor is loaded when the rules in use already consult it.
        let nat = "nat-anchor \"com.apple/*\" all\nrdr-anchor \"app.nest\" all\nrdr-anchor \"com.apple/*\" all\n"
        check(PFConfEditor.referencesAnchor(natRules: nat), "the anchor point in the active rules is found")
        check(!PFConfEditor.referencesAnchor(natRules: nat.replacingOccurrences(of: "\"app.nest\"", with: "\"app.nest.other\"")), "a similar name is not Nest's anchor")
        check(!PFConfEditor.referencesAnchor(natRules: nat.replacingOccurrences(of: "rdr-anchor \"app.nest\"", with: "nat-anchor \"app.nest\"")), "a different kind of anchor doesn't redirect")
        check(!PFConfEditor.referencesAnchor(natRules: ""), "no rules, no anchor")

        // One enable reference per restart, given back on uninstall.
        check(PFConfEditor.enableToken(output: "No ALTQ support in kernel\npf enabled\nToken : 17835028163712\n") == "17835028163712", "the enable token is read")
        check(PFConfEditor.enableToken(output: "pfctl: pf already enabled\n") == nil, "output without a token has none")
        let reference = PFConfEditor.EnableReference(bootSession: "A-1", token: "42")
        check(PFConfEditor.EnableReference(saved: reference.saved) == reference, "a saved reference is read back")
        check(PFConfEditor.EnableReference(saved: "A-1 42; rm") == nil && PFConfEditor.EnableReference(saved: "") == nil, "a damaged reference is ignored")
        check(!PFConfEditor.needsEnableReference(reference, bootSession: "A-1", isEnabled: true), "a repeated run takes no second reference")
        check(PFConfEditor.needsEnableReference(reference, bootSession: "B-2", isEnabled: true), "a restart needs a new one")
        check(PFConfEditor.needsEnableReference(nil, bootSession: "A-1", isEnabled: true), "PF turned on by another app is held too")
        check(PFConfEditor.needsEnableReference(reference, bootSession: "A-1", isEnabled: false), "PF that was turned off is enabled again")
        return (passed, failed)
    }
}
