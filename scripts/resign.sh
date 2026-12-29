#!/usr/bin/env bash
# 重签名脚本：在 GitHub Actions macOS runner 上执行
# 依赖环境变量：
#   APP   —— .app 路径（workflow 设置）
#   MODE  —— "adhoc"（默认，占位签名，产出交给 AltStore/Sideloadly 本地重签）
#            或 "cert"（用 Secrets 里的付费证书直接签好，可装）
# cert 模式额外依赖：P12_BASE64 / P12_PASSWORD / MOBILEPROVISION_BASE64
set -euo pipefail

APP="${APP:?缺少 APP 路径}"
MODE="${MODE:-adhoc}"

echo "==> 签名模式: $MODE"

if [ "$MODE" = "adhoc" ]; then
  IDENTITY="-"
  echo "==> 提取原 app entitlements 作为 adhoc 占位"
  codesign -d --entitlements :- "$APP" 2>/dev/null > entitlements.plist || true
  if [ ! -s entitlements.plist ]; then
    cat > entitlements.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict/></plist>
EOF
  fi
else
  echo "==> 解码证书与描述文件"
  [ -z "${P12_BASE64:-}" ] && { echo "缺少 P12_BASE64"; exit 1; }
  [ -z "${MOBILEPROVISION_BASE64:-}" ] && { echo "缺少 MOBILEPROVISION_BASE64"; exit 1; }
  echo "${P12_BASE64}" | base64 -d > cert.p12
  echo "${MOBILEPROVISION_BASE64}" | base64 -d > embedded.mobileprovision

  echo "==> 创建临时 keychain 并导入证书"
  KEYCHAIN="build.keychain"
  KEYCHAIN_PW="temp1234"
  security create-keychain -p "$KEYCHAIN_PW" "$KEYCHAIN"
  security default-keychain -s "$KEYCHAIN"
  security unlock-keychain -p "$KEYCHAIN_PW" "$KEYCHAIN"
  security import cert.p12 -k "$KEYCHAIN" -P "${P12_PASSWORD:-}" -T /usr/bin/codesign
  security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PW" "$KEYCHAIN"

  IDENTITY=$(security find-identity -v -p codesigning "$KEYCHAIN" | grep -oE '"[^"]+"' | head -1 | tr -d '"')
  [ -z "$IDENTITY" ] && { echo "未找到签名身份"; security find-identity -v -p codesigning "$KEYCHAIN"; exit 1; }
  echo "签名身份: $IDENTITY"

  echo "==> 提取描述文件 entitlements"
  security cms -D -i embedded.mobileprovision > provision.plist
  /usr/libexec/PlistBuddy -x -c 'Print :Entitlements' provision.plist > entitlements.plist 2>/dev/null || \
    cat > entitlements.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict/></plist>
EOF
  echo "==> 放入描述文件"
  cp embedded.mobileprovision "$APP/embedded.mobileprovision"
fi

echo "==> 自底向上签名：frameworks / dylibs / bundles"
while IFS= read -r -d '' f; do
  codesign --force --sign "$IDENTITY" "$f" >/dev/null 2>&1 || true
done < <(find "$APP" \( -name "*.framework" -o -name "*.dylib" -o -name "*.bundle" \) -type d -print0 2>/dev/null || true)
find "$APP" -name "*.dylib" -type f -print0 2>/dev/null | while IFS= read -r -d '' f; do
  codesign --force --sign "$IDENTITY" "$f" >/dev/null 2>&1 || true
done

echo "==> 签名 appex 扩展"
find "$APP" -name "*.appex" -type d -print0 2>/dev/null | while IFS= read -r -d '' ex; do
  find "$ex" \( -name "*.framework" -o -name "*.dylib" \) -print0 2>/dev/null | while IFS= read -r -d '' f; do
    codesign --force --sign "$IDENTITY" "$f" >/dev/null 2>&1 || true
  done
  codesign --force --sign "$IDENTITY" "$ex" >/dev/null 2>&1 || true
done

echo "==> 签名主 App"
if [ "$MODE" = "adhoc" ]; then
  codesign --force --sign "$IDENTITY" "$APP"
else
  codesign --force --sign "$IDENTITY" --entitlements entitlements.plist "$APP"
fi

echo "==> 验证签名"
codesign --verify --verbose=2 "$APP" 2>&1 | tail -3 || true

echo "==> 完成（$MODE）"
