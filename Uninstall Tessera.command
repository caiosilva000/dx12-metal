#!/bin/bash
# Double-click in Finder: removes Tessera-macos from Steam (tools/uninstall.sh). Game saves stay.
cd "$(dirname "$0")"
tools/uninstall.sh "$@"
status=$?
echo; read -r -p "Press Return to close." _
exit $status
