#!/bin/zsh
# Runs only the unit test suites and UI tests of the groups a change touches (see Tools/TEST_GROUPS.md).
#   Tools/test-groups.sh documents chat     # named groups
#   Tools/test-groups.sh --changed [base]   # groups for files changed since base (default HEAD), plus uncommitted
#   Tools/test-groups.sh --list             # show the groups
#   --unit-only / --ui-only                 # skip the UI tests / the unit tests
# The UI tests (Tools/ui_tests.py --group) run against the Debug app in build/dd, built first; the long-thread
# test runs only when the group "long" is named.
# Env: DERIVED (unit tests' derived data path, default build/dd-tests).
set -e
cd "$(dirname "$0")/.."

typeset -A groups
# One feature each: a few unit suites and a few UI tests (UI_GROUPS in Tools/ui_tests.py has the same names).
groups[smoke]=""                                  # UI: new chat, send, reply; added to every UI run
groups[chat-turns]="ChatControllerTests ChatPathCacheTests ChatRequestTests WorkingChatTests SubAgentThreadTests SplitViewTests"
groups[automations]="AutomationTests"
groups[composer]="PluginIconTests ComposerReturnTests SlashCommandTests AuthoringRowTests MimeTypeTests"
groups[multi-model]="MultiModelTests"
groups[machines]="MachinePickerTests"
groups[stop]="StopTests"
groups[regenerate]="HistoryMergeTests"
groups[edit]="ConversationFeatureTests"
groups[ratings]="ConversationFeatureTests"
groups[ask-user]=""
groups[reply-content]="InlineTagParsingTests CitationSliceTests ResponseEventTests ThinkingGroupTests RichContentTests ServerMessageTests"
groups[rendering-markdown]="CitationLinkTests DisplayMathTests InlineHighlightTests AngleBracketTests SelectableTextTests HighlightRangeTests SourceTextTests MarkdownBlockQuoteAndFootnoteTests MarkdownImageTests"
groups[rendering-visuals]="FullScreenArtifactTests"
groups[documents]="ArtifactToolTests DocumentAutosaveTests DocumentRichBlockTests DocumentLatexCSVTests DocumentLibraryTests DocumentExportTests DocumentThemeTests DocumentEditingTests DocumentTitleTests SlideDeckTests SlideRenderTests SlideEditingTests SlideThemeLibraryTests HTMLDeckParserTests HTMLDeckSanitizerTests HTMLDeckThemeTests HTMLDeckEditTests HTMLDeckPPTXTests HTMLDeckStandaloneTests HTMLDeckConvertTests HTMLDeckRenderTests"
groups[comments]="DocumentCommentTests"                # floating comments on documents
groups[library]="LibraryTests"
groups[sidebar-search]="SidebarOrganizationTests"
groups[sidebar-rows]="SidebarOrganizationTests SidebarRowHoverTests WorkingChatTests"
groups[folders]="SidebarOrganizationTests"
groups[settings]="UserSettingsTests AppUpdaterTests"
groups[themes]="AppThemeTests"                         # the app's color themes (Settings › Appearance)
groups[plugins]="PluginEventTests PluginModelTests ValveFieldTests ScriptRunnerTests PluginStabilityTests SkillTests SecretsProcessTests"
groups[workspace]="WorkspaceTests SkillTests"
groups[sign-in-session]="SessionTests SignInTests KeychainTests StubServerTests"
groups[network]="APIClientTests SocketTests JSONValueDecodingTests NumericParsingTests"
groups[long]=""  # UI only: the long-thread test, opt-in

# Source file → its groups (a file in no group runs only the smoke test).
group_for() {
  case "$1" in
    *AppTheme*|*DesignSystem/Theme.swift) echo themes ;;
    *Features/Library/*) echo library ;;
    *Features/Documents/DocumentComment*) echo comments documents ;;
    *Features/Documents/*|*Slide*) echo documents ;;
    *FullScreenArtifact*|*Artifact*|*Mermaid*|*Math*) echo rendering-visuals ;;
    *Markdown*|*SourceText*|*Highlights*|*SelectableText*) echo rendering-markdown ;;
    *MultiReply*|*ModelPicker*) echo multi-model ;;
    *AskUser*) echo ask-user ;;
    *MachinePicker*) echo machines ;;
    *Sidebar/SidebarView*) echo sidebar-search sidebar-rows ;;
    *SidebarOrganization*) echo sidebar-rows folders ;;
    *Folder*) echo folders ;;
    *Sidebar/*) echo sidebar-rows ;;
    *ChatBar*|*Composer*|*Slash*|*Authoring*|*LargeChatBar*|*InlineChatBar*) echo composer ;;
    *MessageRow*) echo ratings edit ;;
    *Regenerate*) echo regenerate ;;
    *SubAgent*) echo reply-content chat-turns ;;
    *Automation*) echo automations ;;
    *ReplyContent*|*Reasoning*|*Citations*|*ServerMessage*) echo reply-content ;;
    *ChatController*) echo chat-turns stop ;;
    *Features/Chat/*) echo chat-turns ;;
    *AppModel*|*Keychain*|*LindaApp*|*SSOSignIn*|*SignInView*) echo sign-in-session ;;
    *Plugin*|*Valve*|*Skill*|*Secrets*) echo plugins ;;
    *Workspace*) echo workspace ;;
    *Settings*|*AppUpdater*) echo settings ;;
    *APIClient*|*Socket*|*JSON*|*Session*) echo network ;;
    LindaTests/RenewableSessionTests.swift) echo StubServerTests ;;
    LindaTests/*) basename "$1" .swift ;;
  esac
}

unit=1 ui=1
typeset -a rest
for a in "$@"; do
  case "$a" in
    --unit-only) ui=0 ;;
    --ui-only) unit=0 ;;
    *) rest+=$a ;;
  esac
done
set -- "${rest[@]}"

if [[ "$1" == "--list" ]]; then
  for k in ${(ko)groups}; do echo "$k: ${groups[$k]}"; done
  echo "UI tests:"; python3 Tools/ui_tests.py --list; exit 0
fi

typeset -aU chosen
if [[ "$1" == "--changed" ]]; then
  base=${2:-HEAD}
  for f in $( { git diff --name-only "$base"; git diff --name-only; git ls-files --others --exclude-standard; } | sort -u ); do
    g=$(group_for "$f"); [[ -n "$g" ]] && chosen+=(${=g})
  done
else
  chosen=("$@")
fi
[[ ${#chosen} -eq 0 ]] && chosen=(smoke)  # a change in no group: the smoke test only

typeset -aU suites
for g in $chosen; do
  if (( ${+groups[$g]} )); then suites+=(${=groups[$g]}); else suites+=$g; fi  # else a test suite's own name
done
echo "Groups: $chosen"
if (( unit )) && [[ ${#suites} -gt 0 ]]; then
  args=(); for s in $suites; do args+=(-only-testing:LindaTests/$s); done
  xcodebuild test -scheme Linda -destination 'platform=macOS' -derivedDataPath "${DERIVED:-build/dd-tests}" $args 2>&1 \
    | grep -E "error:|✘|failed|TEST (SUCCEEDED|FAILED)|Executed" | tail -40
fi
if (( ui )); then
  # The smoke test (new chat, send, reply) goes with every UI run.
  ui_groups=${(j:,:)chosen},smoke
  xcodebuild -scheme Linda -destination 'platform=macOS' -derivedDataPath build/dd build 2>&1 | grep -E "error:|BUILD FAILED" && exit 1
  python3 Tools/ui_tests.py --no-build --group "$ui_groups"
fi
