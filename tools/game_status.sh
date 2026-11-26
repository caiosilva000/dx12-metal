#!/bin/bash
# After tools/run_game.sh: our log lines (counted) and the newest Unreal crash message, if any.
appid=${1:-1903340}
R=$HOME/projects/protium-release
grep -a "d3d12mtl" "$R/logs/$appid.log" | grep -v "feature:" | cut -c1-220 | sort | uniq -c | sort -rn | head -${2:-40}
crash=$(ls -td "$R/compatdata/$appid/pfx/drive_c/users/steamuser/AppData/Local/"*/Saved/Crashes/*/ 2>/dev/null | head -1)
if [ -n "$crash" ] && [ "$crash" -nt "$R/logs/$appid.launch.out" ]; then
  echo "--- crash $(basename "$crash"):"
  python3 -I - "$crash/CrashContext.runtime-xml" <<'PY'
import sys, re, html
s = open(sys.argv[1], encoding="utf-8", errors="replace").read()
m = re.search(r"<ErrorMessage>(.*?)</ErrorMessage>", s, re.S)
print(html.unescape(m.group(1)).strip()[:1500] if m else "(no message)")
PY
else
  echo "--- no new crash"
fi
