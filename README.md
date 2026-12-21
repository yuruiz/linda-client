<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/icon-dark.svg">
    <img src=".github/icon-light.svg" alt="Linda app icon" width="128" height="128">
  </picture>
</p>

<h1 align="center">Linda</h1>

A native Mac and iPhone client for [Open WebUI](https://github.com/open-webui/open-webui), written in SwiftUI.

Linda signs in to your own Open WebUI server and gives you chats, models, tools and functions, citations, sub-agents, voice, and a quick-ask bar on the Mac, in an app that feels at home on Apple platforms.

> Linda is an independent project. It is not affiliated with or endorsed by Open WebUI, Anthropic, OpenAI, Google or any model provider.

![Linda on the Mac: a chat whose sub-agents researched e-bikes, with the document they produced open beside it](.github/screenshot.png)

## Download

Get the latest signed and notarized Mac app from [the upstream mubranch/linda-client releases](https://github.com/mubranch/linda-client/releases/latest). Open the `.dmg` and drag Linda to Applications.

## Features

**Chat**
- Streaming replies with thinking, tool calls, citations and sources
- Markdown with code highlighting, tables, math (KaTeX) and diagrams (Mermaid)
- Ask several models at once and compare their replies side by side
- Edit, regenerate, continue and queue messages, with follow-up suggestions
- Slash commands for your Open WebUI prompts, plus model, effort and tool pickers in the chat bar
- Split view, to keep two chats open together

**Agents**
- Sub-agents that research in parallel, each with its own thread you can open
- Automations that run prompts on a schedule
- Tool approvals, and to-do lists the model keeps while it works

**Documents and slides**
- The assistant writes documents and slide decks that open beside the chat
- Every change is saved as a version on your server, so you can go back to any of them
- Themes for decks and documents, plus charts, math and diagrams on the page
- Edit right on the rendered page or slide
- Comment on a passage and the assistant answers in the thread
- Export to PowerPoint, Word and PDF

**Library and organization**
- A Library of every document and deck across your chats
- Pinned chats, folders, archived chats and a search palette

**Voice**
- Dictation, Read Aloud, and a hands-free voice mode

**On the Mac**
- Quick Ask: a floating bar for asking from anywhere, with its own model and folder
- Notifications when a reply or automation finishes
- Optional 1Password vault for secrets

**Workspace and settings**
- Your server's tools, functions and skills
- Per-model settings for admins, including Image Generation
- Personalization and account settings

## Requirements

- Xcode 27.2 or later (the project uses the JSON `.xcproj` format)
- macOS 15 or iOS 18 (Liquid Glass on macOS 26 and iOS 26 and later)
- An Open WebUI server you can sign in to

## Build

1. Clone the repository.
2. Copy the config template and fill in your own values:

   ```bash
   cp Config/Local.xcconfig.template Config/Local.xcconfig
   ```

   | Setting | What it is |
   | --- | --- |
   | `DEVELOPMENT_TEAM` | Your Apple Developer Team ID, for signing |
   | `LINDA_BUNDLE_ID` | A bundle identifier that's unique to your team |
   | `LINDA_DEFAULT_SERVER` | Optional. The server the sign-in screen starts with. Write it as `https:/$()/your.server` because `//` starts a comment in xcconfig files |
   | `LINDA_OP_VAULT` | Optional. The 1Password vault name suggested in Settings |
   | `LINDA_SUFEED_URL` | Optional. The Mac update feed, written as `https:/$()/github.com/OWNER/REPO/releases/latest/download/appcast.xml` |
   | `LINDA_SUPUBLIC_ED_KEY` | Optional. The Sparkle EdDSA public key that verifies Mac updates |

   `Config/Local.xcconfig` is gitignored, so your values stay on your machine.
3. Open `Linda.xcodeproj` and run the `Linda` scheme, or build from the command line:

   ```bash
   xcodebuild -scheme Linda -destination 'platform=macOS' build
   ```

Run the unit tests with:

```bash
xcodebuild -scheme Linda -destination 'platform=macOS' test
```

## Mac updates and releases

Linda uses [Sparkle](https://sparkle-project.org/) on macOS. Leave the two update settings empty to disable updates. Configured builds can check for updates from the Linda menu or Settings → General → Updates.

To publish a build, install GitHub CLI, sign in with `gh auth login`, and have a Developer ID Application certificate for your team. Resolve the project’s packages in Xcode. The Sparkle tools are in the project’s DerivedData folder under `SourcePackages/artifacts/sparkle/Sparkle/bin`. Run `generate_keys -p` there to read the public key. For a new feed without a signing key, run `generate_keys` once. Keep the signing key in Keychain and use the same key for later releases. Set the public key and feed URL in `Config/Local.xcconfig`.

For builds you sign and publish yourself, the script defaults to the `yuruiz/linda-client` fork. Use `--repo OWNER/REPO` to select your own fork. Set `LINDA_SUFEED_URL` to `https:/$()/github.com/OWNER/REPO/releases/latest/download/appcast.xml` for that same repository.

Increment both `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`, commit the changes and push to the target repository. Publication requires a clean working tree. Any existing local or remote `v<version>` tag must point to the commit you are building. Store credentials once with `xcrun notarytool store-credentials Linda`, then check the destination and publish.

```bash
Tools/release.sh --dry-run --repo OWNER/REPO
Tools/release.sh --notary-profile Linda --repo OWNER/REPO
```

The script signs and notarizes the DMG, verifies the signed appcast entry, and publishes both to the GitHub release for `v<version>`. Use `--keep-history` on subsequent releases to include the previous feed. For a local test, run `Tools/release.sh --skip-notarize --skip-upload` and inspect the files under `build/`. See `Tools/release.sh --help` for all options.

## Optional: 1Password

On the Mac, Linda can read secrets from a 1Password vault through a service account and the `op` command-line tool (installed with Homebrew). Set it up in Settings › Secrets. Nothing is read from 1Password unless you turn it on.

## Third-party code

Math and diagrams in replies are rendered with [KaTeX](https://katex.org) and [Mermaid](https://mermaid.js.org), which are loaded from jsDelivr at runtime. Both are MIT licensed.

## Contributions

This is a personal project shared as-is. Pull requests aren't accepted, including AI-generated ones, and the repository is set up so only its owner can open them. You're welcome to fork it under the license below.

## License

[MIT](LICENSE)
