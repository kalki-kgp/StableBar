#!/bin/zsh
# Builds StableBar, signs it and puts it in Applications in place of the copy there, which goes to the Trash.
#
# macOS ties permissions such as Accessibility to an app's signature. An ad-hoc signature is new with every build, so
# each one would ask again; one certificate keeps them. Name yours once for this clone:
#
#   git config stablebar.signingIdentity "Apple Development: …"     (security find-identity -v -p codesigning lists them)
set -eu
cd "${0:A:h:h}"
identity=${SIGNING_IDENTITY:-$(git config stablebar.signingIdentity || true)}
[[ -n $identity ]] || { print -u2 "Name a certificate first: git config stablebar.signingIdentity NAME"; exit 1 }
installed=/Applications/StableBar.app
bar=$installed/Contents/MacOS/StableBar
SIGNING_IDENTITY=$identity ./scripts/build.sh
codesign --verify --deep --strict dist/StableBar.app
if [[ -e $installed ]]; then
    "$bar" --quit > /dev/null 2>&1 || true
    for _ in {1..40}; do pgrep -f "^$bar" > /dev/null || break; sleep 0.25; done
    if pgrep -f "^$bar" > /dev/null; then print -u2 "StableBar is still running, so nothing was replaced."; exit 1; fi
    mv "$installed" ~/.Trash/"StableBar $(date +%Y-%m-%d\ %H.%M.%S).app"
fi
ditto dist/StableBar.app "$installed"
open -g "$installed"
print "Installed $(plutil -extract StableBarSourceRevision raw "$installed/Contents/Info.plist")."
