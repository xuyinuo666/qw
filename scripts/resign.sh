#!/usr/bin/env bash
# 重签名脚本：在 GitHub Actions macOS runner 上执行
# 依赖环境变量：
#   APP      —— .app 路径（workflow 设置）
#   BIN_NAME —— 主二进制名（默认 wework）
#   MODE     —— "adhoc"（默认，占位签名，产出交给 AltStore/Sideloadly/爱思等本地重签）
#               或 "cert"（用 Secrets 里的付费证书直接签好，可装）
# cert 模式额外依赖：P12_BASE64 / P12_PASSWORD / MOBILEPROVISION_BASE64

APP="${APP:-}"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
  echo "::error::缺少有效的 APP 路径: '$APP'"
  exit 1
fi

MODE="${MODE:-adhoc}"
BIN_NAME="${BIN_NAME:-wework}"
echo "==> 签名模式: $MODE (APP=$APP, BIN=$BIN_NAME)"

if [ "$MODE" = "cert" ]; then
  set -euo pipefail
  echo "==> 解码证书与描述文件"
  [ -z "${P12_BASE64:-}" ] && { echo "::error::缺少 P12_BASE64"; exit 1; }
  [ -z "${MOBILEPROVISION_BASE64:-}" ] && { echo "::error::缺少 MOBILEPROVISION_BASE64"; exit 1; }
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
  [ -z "$IDENTITY" ] && { echo "::error::未找到签名身份"; security find-identity -v -p codesigning "$KEYCHAIN"; exit 1; }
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
else
  # adhoc 模式：不启用 set -e，避免 macOS bash 3.2 边界问题或第三方子包告警阻断出包
  IDENTITY="-"
fi

sign_item() {
  local target="$1"
  shift
  local err=""
  local rc=0
  if [ "$#" -gt 0 ]; then
    err=$(codesign --force --sign "$IDENTITY" "$@" "$target" 2>&1) || rc=$?
  else
    err=$(codesign --force --sign "$IDENTITY" "$target" 2>&1) || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    local oneline
    oneline=$(printf '%s' "$err" | tr '\n' ' ' | sed 's/  */ /g')
    if [ "$MODE" = "cert" ]; then
      echo "::error::cert 签名失败 ($target): $oneline"
      exit 1
    else
      echo "::warning::adhoc 签名跳过 ($target): $oneline"
      return 1
    fi
  fi
  return 0
}

echo "==> 清理扩展属性与纯资源 bundle 残留签名"
xattr -cr "$APP" 2>/dev/null || true
find "$APP" -path "*.bundle/*" -name "_CodeSignature" -type d -print0 2>/dev/null | while IFS= read -r -d '' cs; do
  rm -rf "$cs"
done
rm -rf "$APP/_CodeSignature"

echo "==> 1/4 签名所有 dylib"
find "$APP" -type f -name "*.dylib" -print0 2>/dev/null | while IFS= read -r -d '' f; do
  echo "  sign dylib: $f"
  sign_item "$f" || true
done

echo "==> 2/4 自底向上签名所有 framework"
find "$APP" -depth -type d -name "*.framework" -print0 2>/dev/null | while IFS= read -r -d '' f; do
  echo "  sign framework: $f"
  sign_item "$f" || true
done

echo "==> 3/4 签名所有 appex 扩展"
find "$APP" -depth -type d -name "*.appex" -print0 2>/dev/null | while IFS= read -r -d '' ex; do
  echo "  sign appex: $ex"
  sign_item "$ex" || true
done

echo "==> 4/4 签名主 App"
if [ "$MODE" = "cert" ]; then
  sign_item "$APP" --entitlements entitlements.plist
else
  if ! sign_item "$APP"; then
    echo "==> 回退：仅对主二进制 $BIN_NAME 做 adhoc 签名"
    sign_item "$APP/$BIN_NAME" || true
  fi
fi

echo "==> 验证签名"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -5 || true

echo "==> 完成（$MODE）"
exit 0
