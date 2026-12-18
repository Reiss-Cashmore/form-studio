#!/bin/sh
# Xcode Cloud runs this after cloning the repository (Apple: *Writing custom build scripts*). It lives in
# shell/ci_scripts because Xcode Cloud only looks for a ci_scripts directory next to the project or workspace,
# and runs it with that directory as the working directory: the first build, with the script at the repository
# root, found nothing and failed with "Project FormShell.xcodeproj does not exist". It installs XcodeGen if
# the image lacks it, generates shell/FormShell.xcodeproj from shell/project.yml, and writes shell/Versions.xcconfig
# with the version from form/__init__.py and the build number from the commit count, so the TestFlight build names
# the revision it was made from (docs/plans/ipad/11-native-shell.md §3.4).
#
# The same script runs on a developer's Mac:  sh shell/ci_scripts/ci_post_clone.sh
set -eu

ROOT=${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "$0")/../.." && pwd)}   # the checkout: CI names it; here it is two levels up
cd "$ROOT"

if command -v xcodegen >/dev/null 2>&1; then
  XCODEGEN=$(command -v xcodegen)
elif command -v brew >/dev/null 2>&1; then
  brew install -q xcodegen
  XCODEGEN=$(command -v xcodegen)
else
  # no Homebrew on this image: the release's artifact bundle carries the binary and its setting presets side by side,
  # so it is run from where it was unpacked, never copied on its own
  ver=$(curl -fsSL https://api.github.com/repos/yonaskolb/XcodeGen/releases/latest | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p')
  curl -fsSL -o /tmp/xcodegen.zip "https://github.com/yonaskolb/XcodeGen/releases/download/$ver/xcodegen.artifactbundle.zip"
  rm -rf /tmp/xcodegen.bundle && mkdir -p /tmp/xcodegen.bundle && unzip -q /tmp/xcodegen.zip -d /tmp/xcodegen.bundle
  XCODEGEN=$(find /tmp/xcodegen.bundle -type f -name xcodegen -perm -111 | head -1)
fi
[ -n "$XCODEGEN" ] || { echo "ci_post_clone: XcodeGen could not be found or installed" >&2; exit 1; }

VERSION=$(sed -n 's/^__version__ = "\(.*\)"$/\1/p' form/__init__.py | head -1)
[ -n "$VERSION" ] || { echo "ci_post_clone: no __version__ in form/__init__.py" >&2; exit 1; }
BUILD=$(git rev-list --count HEAD 2>/dev/null || echo 1)

cat > shell/Versions.xcconfig <<EOF
// written by shell/ci_scripts/ci_post_clone.sh: do not commit (docs/plans/ipad/11-native-shell.md)
MARKETING_VERSION = $VERSION
CURRENT_PROJECT_VERSION = $BUILD
EOF

cd shell
"$XCODEGEN" generate
echo "ci_post_clone: FormShell $VERSION ($BUILD) generated with $($XCODEGEN --version)"
