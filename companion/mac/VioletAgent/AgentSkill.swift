import Foundation

/// Reviewed instructions staged by Violet. The user's agent installs them only after the draft is sent.
struct AgentSkill {
    static func prompt(support: URL, checkout: URL) -> String {
        """
        Connect this coding session to Violet Agent’s local Preview emulator on this Mac. Keep my current project and coding setup. Read SKILL.md and connection.md in “\(support.appendingPathComponent("agent-skills/violet").path)”. If you support personal skills, install both together as the Violet skill for future chats, preserving any customizations.

        Run the connection checks in connection.md now. Use Violet’s bundled tools and this profile only. Start Preview if off, verify its status and inspect a fresh emulator screenshot. The optional VioletOS sources at “\(checkout.path)” aren’t required to connect. Keep credentials private and leave physical phones untouched.

        Tell me what you verified. If blocked, guide me through one step at a time and retry. Once connected, ask what I’d like to build or test and use Preview to show the result.
        """
    }

    static func stage(support: URL, explicitProfile: Bool = false) throws {
        let fm = FileManager.default
        let folder = support.appendingPathComponent("agent-skills/violet", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = Bundle.main.object(forInfoDictionaryKey: "VioletSourceCommit") as? String ?? "unstamped development build"
        let config = connection(app: Bundle.main.bundleURL, support: support, source: source, explicitProfile: explicitProfile)
        try config.write(to: folder.appendingPathComponent("connection.md"), atomically: true, encoding: .utf8)
        try skill.write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    }

    private static func connection(app: URL, support: URL, source: String, explicitProfile: Bool) -> String {
        // Profile and app names may include spaces, apostrophes and shell metacharacters.
        func quoted(_ path: String) -> String {
            "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let launch = explicitProfile ? #"open "$APP" --args --support-dir "$SUPPORT""# : #"open "$APP""#
        return """
        # Local Violet connection

        App bundle identifier: \(Bundle.main.bundleIdentifier ?? "unknown")
        App source revision: \(source)

        Run locally on the Mac where Violet is installed. Keep these definitions together in the same shell. The bundled client reads the local credentials itself. Never display control.json or pass tokens in chat. If access to the profile or local socket is denied, request permission for that specific operation through your agent’s normal approval flow.

        ```sh
        APP=\(quoted(app.path))
        SUPPORT=\(quoted(support.path))
        violet_ctl() {
            "$APP/Contents/Helpers/toolchain/bin/python3" -IB "$APP/Contents/Resources/violet-runtime/tools/violet_emu.py" ctl --support-dir "$SUPPORT" "$@"
        }
        violet_ctl capabilities
        violet_ctl status
        ```

        1. If the app moved, locate this installation before running commands. If closed, use `\(launch)` and retry. If setup is still visible, ask the user to choose Open emulator. For an Xcode build without bundled tools, use the checkout fallback in SKILL.md.
        2. Confirm supportDir matches this profile. If state is off, run `violet_ctl start`. If starting, wait and retry status for up to a minute. Never reset storage or switch to a physical phone to fix a failed check.
        3. When running and ramAttached are true, run `violet_ctl screenshot "$SUPPORT/screenshots/preview.png"` and inspect the new PNG. Retry briefly during boot. Report what is visible, or the specific error and the next action. A copied prompt alone does not confirm a connection.
        """
    }

    private static let skill = """
    ---
    name: violet
    description: Build and modify Violet apps, games and VioletOS, test them in Violet Agent Preview, and develop Violet Agent for Mac. Use for requests involving a Violet phone, its emulator, OS or Mac app.
    ---

    # Violet

    Follow the user's existing development workflow and tool permissions. When a choice has a material consequence the user hasn't already agreed to, explain the specific impact and confirm that choice. For example, resetting Preview storage can erase saved apps. An ordinary Preview reboot is part of testing.

    ## Find the project and Preview

    Start with the adjacent connection.md. Its bundled client works independently of a source download. Use the user's existing project. VioletOS, its built-in apps and the Mac app share https://github.com/Immortal-Protocols/VioletOS.git. Only fetch sources if the task needs them and there is no suitable checkout. Read the root README.md and AGENTS.md for builds and tests.

    For a development build without the bundled client, keep SUPPORT from connection.md and run this alternative helper from the matching VioletOS checkout.

    ```sh
    violet_ctl() { python3 tools/violet_emu.py ctl --support-dir "$SUPPORT" "$@"; }
    violet_ctl capabilities
    violet_ctl status
    ```

    Follow the same startup and verification steps in connection.md. For startup errors, try `violet_ctl logs host` and `violet_ctl logs runtime`. Keep control tokens and credentials out of prompts, skills and logs.

    ## Make an app or game

    Start from the user's code, assets or an example in `$SUPPORT/agent-workspace-template`. The template's AGENTS.md describes the bundled builder's app formats and device APIs. Projects can live anywhere. For Preview's build command, stage the app in a managed workspace, such as the active workspace or a copy of the template under mac-builds. For example, set NAME to the app's directory name and TITLE to its display name.

    ```sh
    WORKSPACE="$SUPPORT/mac-builds/external"
    mkdir -p "$SUPPORT/mac-builds"
    if [ ! -e "$WORKSPACE" ]; then
        ditto "$SUPPORT/agent-workspace-template" "$WORKSPACE"
    fi
    ```

    For Rust, copy `apps/example` (Stopwatch) to `apps/$NAME` in the workspace and set the Cargo.toml package name to match. For Python, copy `python/tally` to `python/$NAME` and edit main.py. Set the display name in app.txt. For an existing project, sync the relevant files into the corresponding staging directory before building. Keep editing the original sources. Set LANGUAGE to rust or python.

    ```sh
    violet_ctl apps build "$NAME" --workspace "$WORKSPACE" --language "$LANGUAGE"
    # Set ARTIFACT to the path field from the successful build.
    violet_ctl apps install "$NAME" "$ARTIFACT" --title "$TITLE" --launch
    ```

    For quick iterations, try `violet_ctl apps hotswap "$NAME" "$ARTIFACT"`. To reopen an installed app, use `violet_ctl apps launch "$NAME"`. Check the screen with `violet_ctl screenshot "$SUPPORT/screenshots/preview.png"`. Use `violet_ctl wake` if asleep, `violet_ctl tap X Y` or `violet_ctl swipe X1 Y1 X2 Y2` to interact, and a second screenshot to check the result. If input appears ignored, check focus and screen state with `violet_ctl status`.

    ## Change VioletOS

    `violet_ctl os status` identifies the active image. For a built-in app, `violet_ctl os build-app "$NAME" --no-patch --no-reboot` prepares its sources. The returned artifact path helps locate the active source tree, usually `$SUPPORT/os-workspace` for a bundled app or the checkout for a development build. Edit `apps/open/$NAME` there or bring in changes from your own repo. Run `violet_ctl os build-app "$NAME"` to apply the change, then open the app and test it.

    For kernel or service changes, follow the checkout's AArch64 build guide. Use `violet_ctl os apply --help` for image and initfs options. Check the booted version and test a normal restart.

    ## Try it on a phone

    Pair through Violet in the sidebar. For a supported OS build from a checkout, Preview's Review & Send prepares the phone build. Match the confirmation code on the phone. See companion/mac/README.md for requirements and docs/developing-on-your-violet.md for trials and device-specific installation. The phone and Preview are separate targets.

    ## Change Violet Agent for Mac

    The Swift app is in companion/mac/VioletAgent. From companion/mac, run `xcodegen generate` and `open VioletAgent.xcodeproj` to build and run in Xcode. For a separate test app with a bundled emulator, use `bash companion/mac/scripts/build_dev_preview_app.sh --skip-dmg` from the repo root. See companion/mac/README.md for dependencies and tests. Launch the build and exercise the changed flow. For distribution, see companion/mac/UPDATER.md.
    """
}
