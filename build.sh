#!/bin/zsh
# Builds Always On and installs it to ~/Applications.
#   ./build.sh          build, test, install, open
#   ./build.sh --no-install   build and test only
set -euo pipefail
cd "${0:A:h}"

./test.sh

APP=build/AlwaysOn.app
rm -rf build
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
swiftc -O -swift-version 5 -parse-as-library AlwaysOn.swift -o $APP/Contents/MacOS/AlwaysOn
cp Info.plist $APP/Contents/Info.plist
cp always-on.sh $APP/Contents/Resources/always-on.sh
chmod 755 $APP/Contents/Resources/always-on.sh
codesign --force --sign - $APP
echo "Built $APP"

[[ ${1:-} == --no-install ]] && exit 0

pkill -x AlwaysOn 2>/dev/null && sleep 1 || true
mkdir -p ~/Applications
rm -rf ~/Applications/AlwaysOn.app
cp -R $APP ~/Applications/AlwaysOn.app
# The terminal command runs the same script as the app.
mkdir -p ~/.local/bin
ln -sf ~/Applications/AlwaysOn.app/Contents/Resources/always-on.sh ~/.local/bin/always-on
open ~/Applications/AlwaysOn.app
echo "Installed ~/Applications/AlwaysOn.app and ~/.local/bin/always-on"
