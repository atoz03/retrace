#!/bin/bash
# Build the persistent, signed development app. --package-only stages it for transfer.
#
# RETRACE_PROFILE=lean (the default) builds without on-device Smart Search: no llama.cpp, Ettin runtime or
# embedding helper are needed or bundled. RETRACE_PROFILE=full needs Vendors/llamacpp (scripts/build_llama_embedding.sh)
# and Vendors/ettin-runtime/Runtime (scripts/build_ettin_runtime.py) and bundles both.
set -euo pipefail
cd "$(dirname "$0")"
RETRACE_BUILD_PATH="${RETRACE_BUILD_PATH:-$PWD/.build}"
RETRACE_DEV_APP="/Applications/Retrace Dev.app"
export RETRACE_PROFILE="${RETRACE_PROFILE:-lean}"
RETRACE_RERANKER_RUNTIME="Vendors/ettin-runtime/Runtime"
if [[ "${1:-}" != "" && "${1:-}" != "--build-only" && "${1:-}" != "--package-only" ]]; then
    echo 'Usage: [RETRACE_PROFILE=lean|full] ./dev.sh [--build-only|--package-only]' >&2
    exit 1
fi
if [[ "$RETRACE_PROFILE" != "lean" && "$RETRACE_PROFILE" != "full" ]]; then
    echo "RETRACE_PROFILE must be lean or full, not $RETRACE_PROFILE." >&2
    exit 1
fi
RETRACE_DEV_IDENTITY="${RETRACE_DEV_SIGNING_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development:/ { print $2; exit }')}"
if [[ -z "$RETRACE_DEV_IDENTITY" ]]; then
    echo 'A certificate-backed development signing identity is required. Set RETRACE_DEV_SIGNING_IDENTITY if needed.' >&2
    exit 1
fi
# Fail before the build, not after it, when the identity cannot sign. Over SSH that is usually a locked login keychain.
RETRACE_SIGN_PROBE="$(mktemp -d)"
cp /usr/bin/true "$RETRACE_SIGN_PROBE/probe"
if ! codesign --force --sign "$RETRACE_DEV_IDENTITY" "$RETRACE_SIGN_PROBE/probe" >/dev/null 2>&1; then
    rm -rf "$RETRACE_SIGN_PROBE"
    echo "Cannot sign with $RETRACE_DEV_IDENTITY. Over SSH the login keychain is usually locked:" >&2
    echo '  security unlock-keychain ~/Library/Keychains/login.keychain-db' >&2
    exit 1
fi
rm -rf "$RETRACE_SIGN_PROBE"
if [[ "${1:-}" != "--package-only" ]] && lsof -t "$RETRACE_DEV_APP/Contents/MacOS/Retrace Dev" >/dev/null 2>&1; then
    echo 'Quit Retrace Dev before replacing its bundle. Production Retrace can stay open.' >&2
    exit 1
fi
if [[ "$RETRACE_PROFILE" == "full" ]]; then
    if [[ -e Search/Reranker/Runtime ]]; then
        echo "Move the generated runtime from Search/Reranker/Runtime to $RETRACE_RERANKER_RUNTIME (it would be bundled twice)." >&2
        exit 1
    fi
    if [[ ! -f Vendors/llamacpp/lib/libllamacpp.a || ! -x "$RETRACE_RERANKER_RUNTIME/RetraceRerankerHelper" ]]; then
        echo 'The full profile needs the embedding library and packaged Ettin runtime (see README).' >&2
        exit 1
    fi
fi
# --disable-keychain: the only download, Sparkle's binary artifact, is public, and a keychain lookup fails over SSH.
swift build -c release --disable-sandbox --disable-keychain --manifest-cache none --jobs "${RETRACE_BUILD_JOBS:-4}" --scratch-path "$RETRACE_BUILD_PATH"
RETRACE_BIN_PATH="$(swift build -c release --disable-keychain --manifest-cache none --show-bin-path --scratch-path "$RETRACE_BUILD_PATH")"
mkdir -p "$RETRACE_BUILD_PATH"
RETRACE_STAGE="$(mktemp -d "$RETRACE_BUILD_PATH/retrace-dev.XXXXXX")"
trap 'rm -rf "$RETRACE_STAGE"' EXIT
python3 - "$PWD" "$RETRACE_BIN_PATH" "$RETRACE_STAGE" "$RETRACE_BUILD_PATH" "$RETRACE_PROFILE" <<'PY'
import pathlib, plistlib, re, shutil, subprocess, sys
root, binaries, stage, build_root = map(pathlib.Path, sys.argv[1:5])
full_profile = sys.argv[5] == 'full'
contents = stage/'Retrace Dev.app'/'Contents'
(contents/'MacOS').mkdir(parents=True)
(contents/'Resources').mkdir()
(contents/'Frameworks').mkdir()
(contents/'Library'/'Helpers').mkdir(parents=True)
(contents/'Library'/'LaunchAgents').mkdir()
shutil.copy2(binaries/'RetraceCLI', contents/'MacOS'/'RetraceCLI')
for name in ['RetraceEmbeddingHelper', 'RetraceCrashRecoveryHelper'] if full_profile else ['RetraceCrashRecoveryHelper']:
    shutil.copy2(binaries/name, contents/'Library'/'Helpers'/name)
shutil.copy2(binaries/'Retrace', contents/'MacOS'/'Retrace Dev')
for name in ['Retrace_Retrace.bundle', 'Retrace_Search.bundle']:
    shutil.copytree(binaries/name, contents/'Resources'/name, symlinks=True)
if full_profile:
    # Found by EttinReranker.bundledRuntimeURL as Runtime/ in the Search resources.
    shutil.copytree(root/'Vendors/ettin-runtime/Runtime', contents/'Resources/Retrace_Search.bundle/Contents/Resources/Runtime',
                    symlinks=True)
shutil.copy2(root/'THIRD_PARTY_NOTICES.md', contents/'Resources'/'THIRD_PARTY_NOTICES.md')
for lproj in (root/'UI'/'Resources').glob('*.lproj'):
    shutil.copytree(lproj, contents/'Resources'/lproj.name, symlinks=True)
launch = plistlib.loads((root/'UI/LaunchAgents/io.retrace.app.crash-recovery.plist').read_bytes())
launch['Label'] = 'io.retrace.app.dev.crash-recovery'
launch['MachServices'] = {'io.retrace.app.dev.crash-recovery': True}
(contents/'Library/LaunchAgents/io.retrace.app.dev.crash-recovery.plist').write_bytes(plistlib.dumps(launch))
shutil.copy2(root/'AppIcon.icns', contents/'Resources'/'AppIcon.icns')
framework = next((build_root/'artifacts').rglob('Sparkle.framework'))
shutil.copytree(framework, contents/'Frameworks'/'Sparkle.framework', symlinks=True)
with (root/'UI'/'Info.plist').open('rb') as f: info=plistlib.load(f)
info={k:v for k,v in info.items() if not(isinstance(v,str) and '$(' in v)}
project = (root/'project.yml').read_text()
version = re.search(r'MARKETING_VERSION:\s*"?([^"\s]+)', project).group(1)
build = re.search(r'CURRENT_PROJECT_VERSION:\s*"?([^"\s]+)', project).group(1)
info.update(CFBundleIdentifier='io.retrace.app.dev', CFBundleExecutable='Retrace Dev',
            CFBundleName='Retrace', CFBundleDisplayName='Retrace', CFBundlePackageType='APPL',
            CFBundleShortVersionString=version, CFBundleVersion=build, CFBundleIconFile='AppIcon',
            CFBundleDevelopmentRegion='en', CFBundleLocalizations=['en', 'zh-Hans'],
            RetraceIsDevBuild=False, RetraceBuildConfig='Release', RetraceForkName='atoz03/retrace',
            SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False,
            RetraceGitBranch=subprocess.check_output(['git','branch','--show-current'],text=True).strip(),
            RetraceGitCommit=subprocess.check_output(['git','rev-parse','--short','HEAD'],text=True).strip(),
            RetraceGitCommitFull=subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip(),
            RetraceLocalChangesIncluded=bool(subprocess.check_output(['git','status','--porcelain'],text=True).strip()),
            CFBundleURLTypes=[{'CFBundleURLName':'io.retrace.app.dev','CFBundleURLSchemes':['retrace-dev']}])
with (contents/'Info.plist').open('wb') as f: plistlib.dump(info,f)
PY
install_name_tool -add_rpath @executable_path/../Frameworks "$RETRACE_STAGE/Retrace Dev.app/Contents/MacOS/Retrace Dev"
install_name_tool -add_rpath @executable_path/../Frameworks "$RETRACE_STAGE/Retrace Dev.app/Contents/MacOS/RetraceCLI"
# Drop local and Swift symbol tables from our executables and the bundled frameworks before they are signed.
while IFS= read -r -d '' binary; do
    if /usr/bin/file -b "$binary" | /usr/bin/grep -q 'Mach-O'; then
        strip -x -T "$binary"
    fi
done < <(/usr/bin/find "$RETRACE_STAGE/Retrace Dev.app/Contents/MacOS" "$RETRACE_STAGE/Retrace Dev.app/Contents/Library/Helpers" \
    "$RETRACE_STAGE/Retrace Dev.app/Contents/Frameworks" -type f -print0)
if [[ "$RETRACE_PROFILE" == "full" ]]; then
    scripts/sign_ettin_runtime.sh "$RETRACE_STAGE/Retrace Dev.app/Contents/Resources/Retrace_Search.bundle/Contents/Resources/Runtime" "$RETRACE_DEV_IDENTITY"
fi
for helper in "$RETRACE_STAGE/Retrace Dev.app/Contents/Library/Helpers/"* "$RETRACE_STAGE/Retrace Dev.app/Contents/MacOS/RetraceCLI"; do
    codesign --force --sign "$RETRACE_DEV_IDENTITY" "$helper"
done
python3 scripts/dev_app_identity.py sign "$RETRACE_STAGE/Retrace Dev.app" --identity "$RETRACE_DEV_IDENTITY"
if [[ "$RETRACE_PROFILE" == "lean" ]]; then
    python3 scripts/check_lean_bundle.py "$RETRACE_STAGE/Retrace Dev.app"
fi
if [[ "${1:-}" == "--package-only" ]]; then
    RETRACE_DEV_PACKAGE="$RETRACE_BUILD_PATH/Retrace Dev.app"
    # The build cache owns this disposable staging bundle; installed applications are untouched.
    rm -rf "$RETRACE_DEV_PACKAGE"
    ditto "$RETRACE_STAGE/Retrace Dev.app" "$RETRACE_DEV_PACKAGE"
    python3 scripts/dev_app_identity.py verify "$RETRACE_DEV_PACKAGE"
    echo "Packaged signed development app ($RETRACE_PROFILE profile): $RETRACE_DEV_PACKAGE"
    exit 0
fi
# Replace the bundle rather than merging resources left by older build layouts.
python3 - "$RETRACE_STAGE/Retrace Dev.app" "$RETRACE_DEV_APP" <<'INSTALL'
import pathlib, shutil, subprocess, sys, uuid
source, destination = map(pathlib.Path, sys.argv[1:])
previous = destination.with_name('.retrace-dev-previous-' + uuid.uuid4().hex)
if destination.exists(): destination.rename(previous)
try:
    subprocess.run(['ditto', str(source), str(destination)], check=True)
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(destination)], check=True)
except BaseException:
    if destination.exists(): shutil.rmtree(destination)
    if previous.exists(): previous.rename(destination)
    raise
else:
    if previous.exists(): shutil.rmtree(previous)
INSTALL
echo "Installed signed development app: $RETRACE_DEV_APP"
if [[ "${1:-}" != "--build-only" ]]; then
    open "$RETRACE_DEV_APP"
fi
