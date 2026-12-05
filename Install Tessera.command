#!/bin/bash
# Double-click in Finder: installs Tessera-macos for Steam (tools/install.sh). A runtime archive
# (tessera-runtime-*.tar.xz) next to this file is used when there is one.
cd "$(dirname "$0")"
tar=$(ls -t tessera-runtime-*.tar.xz 2>/dev/null | head -1)
tools/install.sh ${tar:+--runtime "$tar"} "$@"
status=$?
echo; read -r -p "Press Return to close." _
exit $status
