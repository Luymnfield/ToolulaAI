#!/bin/zsh
# 把 build/Toolula Core.app 安装到 /Applications 并重新注册
set -e
cd "$(dirname "$0")/.."
osascript -e 'quit app "Toolula Core"' 2>/dev/null || true
for old in "Leonix" "Toolula AI"; do osascript -e "quit app \"$old\"" 2>/dev/null || true; done   # 改名前的旧版
for i in {1..20}; do pgrep -f "/Applications/(Toolula Core|Leonix|Toolula AI).app/Contents/MacOS/ToolulaAI" >/dev/null || break; sleep 0.5; done
rm -rf "/Applications/Toolula Core.app"
# 改名前的旧版 (Leonix.app / Toolula AI.app) 放进废纸篓; 数据都在 ~/Toolula, 不受影响
for old in "Leonix" "Toolula AI"; do [[ -d "/Applications/$old.app" ]] && /usr/bin/trash "/Applications/$old.app"; done; true
ditto "build/Toolula Core.app" "/Applications/Toolula Core.app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/Toolula Core.app"
echo "installed /Applications/Toolula Core.app"
