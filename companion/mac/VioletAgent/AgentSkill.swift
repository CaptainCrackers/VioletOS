import Foundation

/// Reviewed instructions staged by Violet. The user's agent installs them only after the draft is sent.
struct AgentSkill {
    static func prompt(support: URL, checkout: URL) -> String {
        """
        Set up Violet for this and future chats. Work only in the Violet locations below. Leave unrelated projects untouched. Ask for access if needed. Read the official skill at \(support.appendingPathComponent("agent-skills/violet/SKILL.md").path). Install it as your personal Violet skill using your supported skill location, preserving existing instructions. If skills are unavailable, save reusable instructions and explain how to use them. Violet is preparing the source at \(checkout.path). Wait for the download, use that checkout as your working directory, verify its version and read README.md and companion/mac/README.md. If Quick start is still on screen, ask me to click Next. Otherwise open Violet if needed. Verify the Preview connection for support directory \(support.path). Prepare app, OS and Mac development as described in the skill. Keep credentials private and existing permissions intact. Report what works, then ask what I'd like to make.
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

        Rediscover and confirm the intended running profile on each new session. Treat these values as hints if the app was updated or moved. Never copy control tokens or account credentials into skills, prompts or logs.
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

    Read the adjacent connection.md, discover the current app and intended profile, and verify its version. When installing this skill, copy both files into the agent's supported personal skill directory so new chats can discover it. Preserve existing skills and configuration. Verify discovery in a new chat when the agent supports that check. If discovery requires a restart, say so.

    ## Connect

    Check for a running Violet Agent first. If needed, open it using the verified bundle path or resolve its bundle identifier if it moved. If the recorded profile is stale, rediscover the live connection. Ask which copy to use only when the target is ambiguous. If launching is unavailable, ask the user to open it. Respect existing permissions. Never assume Violet's ChatGPT sign-in also signs in another coding app.

    Locate the source checkout prepared by Violet setup. If setup is still downloading it, wait before cloning. Read README.md, AGENTS.md and companion/mac/README.md. VioletOS and the Mac app share https://github.com/Immortal-Protocols/VioletOS.git. If absent, clone into an available development folder. Prefer the app's recorded source revision. Preserve existing edits and report incompatible tooling instead of resetting a checkout.

    From that checkout run python3 tools/violet_emu.py ctl --support-dir SUPPORT capabilities and status, substituting the confirmed support path. Use that exact support path for every command. The CLI reads the private local control manifest itself. Never display or embed its token. Prefer bundled tools and the matching source version. Read command --help and capability errors before assuming a workflow exists. Diagnose startup problems with ctl logs host and ctl logs runtime.

    ## Build apps

    Prefer Rust. Read SUPPORT/agent-workspace-template/AGENTS.md and its example. If the template is still being prepared, wait for setup or report the actual error. Copy the shipped template into SUPPORT/mac-builds/external only if absent. Preserve existing files and apps. Edit apps/NAME in that writable workspace.

    Run ctl apps build NAME --workspace WORKSPACE. On success, use the returned artifact path with ctl apps install NAME ARTIFACT --title TITLE --launch. These are subcommands after the full python3 tools/violet_emu.py ctl --support-dir SUPPORT prefix. Keep builds within the managed workspace. Use the current build result, not a stale artifact.

    Use ctl status, wake, screenshot OUTPUT.png, tap X Y and apps launch NAME. Check the app is in front and the screen awake. If screenOff stays true or focused stays false, retry Wake from Preview and verify again before tapping. Ask before a disruptive restart. Inspect an actual screenshot before choosing coordinates. Verify visible changes after tapping. A successful input response alone does not prove the app handled it. Confirm installed apps remain available after an ordinary Preview restart when persistence matters.

    ## Modify VioletOS

    Check the active image with ctl os status. For a built-in app, run ctl os build-app NAME --no-patch --no-reboot first. This prepares the writable sources without changing the running emulator. Confirm the root from the returned artifact path before editing apps/open/NAME. A bundled install normally uses SUPPORT/os-workspace. A development build may use a checkout instead. Do not assume the separately downloaded source is active. Run ctl os build-app NAME to apply the edit to Preview, then launch and verify the visible result. Read command help and the returned build status.

    For kernel, services or broader OS changes, follow the repository's AArch64 build instructions, then inspect ctl os apply --help to apply the resulting image and initfs to Preview. Verify the actual booted version and normal restart behavior. Keep physical phone changes explicit. Follow the selected board guide and obtain authorization before flashing a phone. Preserve Android and user data as the board guide requires.

    ## Modify Violet Agent for Mac

    Prepare the Mac sources by reading companion/mac/README.md and the relevant code. Use an isolated development branch or worktree without discarding existing changes. Build a separate development Preview following the Mac guide and test its real launcher, window controls, chat and emulator paths. Check required tools and disk space before a large build. Run the repository's checks appropriate to the change. Do not publish or replace the regular app unless requested.

    ## Future chats

    Rediscover the running app, version and profile each time. Open it when possible, confirm the connection, and continue from the user's actual request. Keep the skill references current after updates. Report evidence from real builds, screenshots and interaction honestly. Preserve credentials and existing tool permissions. Ask before deleting saved work, flashing physical hardware or publishing changes unless already authorized.
    """
}
