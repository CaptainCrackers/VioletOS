import Foundation

/// Reviewed instructions staged by Violet. The user's agent installs them only after the draft is sent.
struct AgentSkill {
    static func prompt(support: URL, checkout: URL) -> String {
        """
        Set up Violet for this and future chats. Install the Violet skill from \(support.appendingPathComponent("agent-skills/violet").path) in your personal skills folder, including SKILL.md and connection.md. If you use a different format, adapt the guide for future chats.

        Violet is preparing the VioletOS and Mac app sources at \(checkout.path). Get ready to build apps and games, modify VioletOS and work on the Mac app. Open Violet Agent if needed and check Preview using \(support.path). Tell me what's ready and ask what I'd like to make.
        """
    }

    static func stage(support: URL) throws {
        let fm = FileManager.default
        let folder = support.appendingPathComponent("agent-skills/violet", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = Bundle.main.object(forInfoDictionaryKey: "VioletSourceCommit") as? String ?? "unstamped development build"
        let app = Bundle.main.bundleURL.path
        let config = """
        # Local Violet connection

        App path (verify it still exists): \(app)
        App bundle identifier: \(Bundle.main.bundleIdentifier ?? "unknown")
        App source revision: \(source)
        Initial support directory: \(support.path)

        Use these details to find this installation if Violet is closed or multiple copies are running.
        """
        try config.write(to: folder.appendingPathComponent("connection.md"), atomically: true, encoding: .utf8)
        try skill.write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    }

    private static let skill = """
    ---
    name: violet
    description: Build and modify Violet apps, games and VioletOS, test them in Violet Agent Preview, and develop Violet Agent for Mac. Use for requests involving a Violet phone, its emulator, OS or Mac app.
    ---

    # Violet

    Follow the user's existing development workflow and tool permissions. When a choice has a material consequence the user hasn't already agreed to, explain the specific impact and confirm that choice. For example, resetting Preview storage can erase saved apps. An ordinary Preview reboot is part of testing.

    ## Find the project and Preview

    VioletOS, its built-in apps and the Mac app share https://github.com/Immortal-Protocols/VioletOS.git. Quick start prepares a checkout in the background. Use the user's existing project or the prepared sources. If the download failed, clone the repo into a free development folder. The root README.md and AGENTS.md cover the build and tests.

    For Preview work, use the running Violet Agent or open the app listed in the adjacent connection.md with `open "$APP"`. That file also gives the support directory and source revision for this installation. If the app moved or the profile changed, resolve the current target. When multiple copies match, check which one the user means.

    From the VioletOS checkout, set SUPPORT to that profile's support directory. Define this shell helper for the examples below.

    ```sh
    violet_ctl() { python3 tools/violet_emu.py ctl --support-dir "$SUPPORT" "$@"; }
    violet_ctl capabilities
    violet_ctl status
    ```

    The CLI handles authentication. Keep control tokens and credentials out of prompts, skills and logs. If Preview is stopped, use `violet_ctl start`. If onboarding is blocking Preview, finish the other setup work and tell the user that Next opens Preview. For startup errors, try `violet_ctl logs host` and `violet_ctl logs runtime`.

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
