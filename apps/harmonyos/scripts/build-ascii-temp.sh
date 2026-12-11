#!/usr/bin/env bash
# HM互传 HarmonyOS 纯 ASCII 临时目录构建脚本
#
# 背景：在包含中文的路径下构建时，
# hvigor/JDK 工具链对非 ASCII 路径的兼容性不稳定。本脚本把 apps/harmonyos 的构建输入
# 复制到纯 ASCII 临时目录再构建：不搬家、不修改原仓库签名配置、不安装、不提交。
#
# 临时工程布局：<临时目录>/harmonyos/（保持工程目录名 harmonyos，产物名与
# apps/harmonyos/README.md 中的 harmonyos-default-signed.app 一致）。
#
# 用法：
#   apps/harmonyos/scripts/build-ascii-temp.sh                  # assembleApp（release，默认）
#   apps/harmonyos/scripts/build-ascii-temp.sh --target hap     # assembleHap（release）
#   apps/harmonyos/scripts/build-ascii-temp.sh --dry-run        # 只检查环境并打印计划
#   apps/harmonyos/scripts/build-ascii-temp.sh --clean          # 清理该仓库对应的临时目录
#   apps/harmonyos/scripts/build-ascii-temp.sh --keep           # 构建后保留临时目录
#   apps/harmonyos/scripts/build-ascii-temp.sh --temp-root DIR  # 指定纯 ASCII 临时根目录
#
# 环境变量：
#   HMTRANS_DEVECO_HOME    覆盖 DevEco Studio 安装目录（默认 /Applications/DevEco-Studio.app/Contents）
#   HMTRANS_ASCII_TMP_ROOT 覆盖临时根目录（默认 /tmp）
#
# 约束：
# - 临时目录由源路径哈希生成，重复运行会 rsync --delete 覆盖为最新源码输入；
# - 构建前记录源 apps/harmonyos/build-profile.json5 的 sha256，构建后再次比对；
# - 临时工程根会创建 node_modules/@ohos/hvigor 与 @ohos/hvigor-ohos-plugin 符号链接，
#   指向 DevEco Studio 自带模块并设置 NODE_PATH；否则项目路径变化后 hvigor 找不到插件
#   （Cannot find module '@ohos/hvigor-ohos-plugin'），会尝试联网安装；
# - --keep 后重复运行会在保留目录上增量构建（build/ 不随 rsync 删除）；需要完全重建时先 --clean；
# - 默认构建成功/失败后都删除临时目录，--keep 保留；--clean 单独清理；
# - 只构建与本地包校验，不安装、不提交、不推送、不修改官网/Release/商店。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$APP_DIR/../.." && pwd)"

DEVECO_HOME="${HMTRANS_DEVECO_HOME:-/Applications/DevEco-Studio.app/Contents}"
TMP_ROOT="${HMTRANS_ASCII_TMP_ROOT:-/tmp}"
TARGET="app"
DRY_RUN=0
KEEP=0
CLEAN=0

usage() {
  sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# {0,1}//'
}

die() {
  echo "错误：$*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)
      [[ $# -ge 2 ]] || die "--target 需要参数 app 或 hap"
      TARGET="$2"; shift 2 ;;
    --target=*)
      TARGET="${1#*=}"; shift ;;
    --temp-root)
      [[ $# -ge 2 ]] || die "--temp-root 需要目录参数"
      TMP_ROOT="$2"; shift 2 ;;
    --temp-root=*)
      TMP_ROOT="${1#*=}"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --keep) KEEP=1; shift ;;
    --clean) CLEAN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数：$1（--help 查看用法）" ;;
  esac
done

[[ "$TARGET" == "app" || "$TARGET" == "hap" ]] || die "--target 只支持 app 或 hap"

TMP_ROOT="${TMP_ROOT%/}"
[[ -n "$TMP_ROOT" ]] || die "临时根目录为空"
PATH_HASH="$(printf '%s' "$APP_DIR" | shasum -a 256 | awk '{print $1}' | cut -c1-8)"
BUILD_DIR="$TMP_ROOT/hmtrans-build-$PATH_HASH"
PROJECT_DIR="$BUILD_DIR/harmonyos"
BUILD_LOG="$BUILD_DIR/build.log"
LOG_ARCHIVE="$REPO_ROOT/work/build-ascii-temp.log"

is_ascii() {
  if printf '%s' "$1" | LC_ALL=C grep -q '[^ -~]'; then
    return 1
  fi
  return 0
}

is_ascii "$BUILD_DIR" || die "临时构建目录不是纯 ASCII：${BUILD_DIR}（可用 --temp-root 指定 ASCII 目录）"
is_ascii "$DEVECO_HOME" || die "DevEco 路径不是纯 ASCII：$DEVECO_HOME"

safe_build_dir() {
  case "$BUILD_DIR" in
    "$TMP_ROOT"/hmtrans-build-*) return 0 ;;
    *) return 1 ;;
  esac
}
safe_build_dir || die "拒绝操作非预期临时目录：$BUILD_DIR"

if [[ $CLEAN -eq 1 ]]; then
  if [[ -d "$BUILD_DIR" ]]; then
    rm -rf -- "$BUILD_DIR"
    echo "已清理临时目录：$BUILD_DIR"
  else
    echo "临时目录不存在，无需清理：$BUILD_DIR"
  fi
  exit 0
fi

NODE_BIN="$DEVECO_HOME/tools/node/bin/node"
HVIGOR_JS="$DEVECO_HOME/tools/hvigor/hvigor/bin/hvigor.js"
HVIGOR_CORE_DIR="$DEVECO_HOME/tools/hvigor/hvigor"
HVIGOR_PLUGIN_DIR="$DEVECO_HOME/tools/hvigor/hvigor-ohos-plugin"
JAVA_HOME_DIR="$DEVECO_HOME/jbr/Contents/Home"
SDK_HOME="$DEVECO_HOME/sdk"
SOURCE_BP="$APP_DIR/build-profile.json5"

command -v rsync >/dev/null 2>&1 || die "缺少 rsync"
command -v shasum >/dev/null 2>&1 || die "缺少 shasum"
for required in "$NODE_BIN" "$HVIGOR_JS" "$HVIGOR_CORE_DIR" "$HVIGOR_PLUGIN_DIR" "$JAVA_HOME_DIR" "$SDK_HOME"; do
  [[ -e "$required" ]] || die "缺少 DevEco 组件：${required}（可用 HMTRANS_DEVECO_HOME 覆盖安装目录）"
done
[[ -f "$SOURCE_BP" ]] || die "缺少 ${SOURCE_BP}（本机构建必需，已被 gitignore；先按 apps/harmonyos/README.md 复制 build-profile.example.json5 并填写签名）"

if [[ "$TARGET" == "app" ]]; then
  HVIGOR_ARGS=(--no-daemon -p product=default -p buildMode=release assembleApp)
  EXPECTED_ARTIFACT="$PROJECT_DIR/build/outputs/default/harmonyos-default-signed.app"
  TARGET_LABEL="assembleApp（release, product=default）"
else
  HVIGOR_ARGS=(--no-daemon --mode module -p module=entry@default -p product=default -p buildMode=release assembleHap)
  EXPECTED_ARTIFACT="$PROJECT_DIR/entry/build/default/outputs/default/entry-default-signed.hap"
  TARGET_LABEL="assembleHap（release, entry@default）"
fi

echo "仓库根目录：$REPO_ROOT"
echo "构建输入：  $APP_DIR"
echo "临时目录：  $BUILD_DIR"
echo "临时工程：  $PROJECT_DIR"
echo "构建目标：  $TARGET_LABEL"
echo "DevEco：    $DEVECO_HOME"
echo "产物预期：  $EXPECTED_ARTIFACT"

if [[ $DRY_RUN -eq 1 ]]; then
  echo "（--dry-run：仅检查上述前置条件，不复制、不构建、不清理）"
  exit 0
fi

cleanup() {
  local status=$?
  if [[ -f "$BUILD_LOG" && -d "$REPO_ROOT/work" ]]; then
    cp -f "$BUILD_LOG" "$LOG_ARCHIVE" 2>/dev/null || true
    echo "构建日志：  $LOG_ARCHIVE"
  fi
  if [[ $KEEP -eq 0 ]]; then
    if [[ -d "$BUILD_DIR" ]]; then
      rm -rf -- "$BUILD_DIR"
      echo "已删除临时目录：${BUILD_DIR}（--keep 可保留）"
    fi
  else
    echo "保留临时目录：$BUILD_DIR"
  fi
  exit $status
}
trap cleanup EXIT

mkdir -p "$PROJECT_DIR"
rsync -a --delete \
  --exclude '.git/' \
  --exclude '.idea/' \
  --exclude '.codegenie/' \
  --exclude '.appanalyzer/' \
  --exclude '.hvigor/' \
  --exclude 'build/' \
  --exclude '.preview/' \
  --exclude '.cxx/' \
  --exclude '.test/' \
  --exclude 'Users/' \
  --exclude '.DS_Store' \
  "$APP_DIR/" "$PROJECT_DIR/"

SOURCE_BP_HASH="$(shasum -a 256 "$SOURCE_BP" | awk '{print $1}')"
TEMP_BP_HASH="$(shasum -a 256 "$PROJECT_DIR/build-profile.json5" | awk '{print $1}')"
[[ "$SOURCE_BP_HASH" == "$TEMP_BP_HASH" ]] || die "复制后的 build-profile.json5 与源不一致，已停止构建"
echo "源 build-profile.json5 sha256：${SOURCE_BP_HASH}（构建前）"

# 临时工程的 hvigor 插件解析：项目路径变化后 hvigor 不会沿用原路径的项目缓存，
# 这里把 DevEco Studio 自带的 hvigor 与 hvigor-ohos-plugin 链接进临时工程根，
# 并通过 NODE_PATH 让插件内部 require('@ohos/hvigor') 也能解析。不联网、不改签名。
mkdir -p "$PROJECT_DIR/node_modules/@ohos"
ln -sfn "$HVIGOR_CORE_DIR" "$PROJECT_DIR/node_modules/@ohos/hvigor"
ln -sfn "$HVIGOR_PLUGIN_DIR" "$PROJECT_DIR/node_modules/@ohos/hvigor-ohos-plugin"
export NODE_PATH="$PROJECT_DIR/node_modules"

cd "$PROJECT_DIR"
echo "执行：JAVA_HOME=$JAVA_HOME_DIR DEVECO_SDK_HOME=$SDK_HOME PATH=$JAVA_HOME_DIR/bin:\$PATH"
printf '      %q ' "$NODE_BIN" "$HVIGOR_JS" "${HVIGOR_ARGS[@]}"
echo

set +e
JAVA_HOME="$JAVA_HOME_DIR" \
PATH="$JAVA_HOME_DIR/bin:$PATH" \
DEVECO_SDK_HOME="$SDK_HOME" \
  "$NODE_BIN" "$HVIGOR_JS" "${HVIGOR_ARGS[@]}" 2>&1 | tee "$BUILD_LOG"
BUILD_STATUS=${PIPESTATUS[0]}
set -e

SOURCE_BP_HASH_AFTER="$(shasum -a 256 "$SOURCE_BP" | awk '{print $1}')"
if [[ "$SOURCE_BP_HASH" != "$SOURCE_BP_HASH_AFTER" ]]; then
  echo "错误：构建期间源 apps/harmonyos/build-profile.json5 被修改，签名配置可能已变化" >&2
  exit 2
fi
echo "源 build-profile.json5 sha256：${SOURCE_BP_HASH_AFTER}（构建后，未变化）"

if [[ $BUILD_STATUS -ne 0 ]]; then
  echo "构建失败（hvigor 退出码 ${BUILD_STATUS}），失败点见上方日志；未安装、未提交。" >&2
  exit "$BUILD_STATUS"
fi

[[ -f "$EXPECTED_ARTIFACT" ]] || die "hvigor 返回成功但找不到预期产物：$EXPECTED_ARTIFACT"

echo "构建产物："
find "$PROJECT_DIR/build" "$PROJECT_DIR/entry/build" -type f \( -name '*.app' -o -name '*.hap' \) 2>/dev/null \
  | while IFS= read -r artifact; do
      echo "  $artifact"
      ls -lh "$artifact" | awk '{print "    大小：" $5}'
      shasum -a 256 "$artifact" | awk '{print "    sha256：" $1}'
    done

ACL_STATUS=0
if command -v python3 >/dev/null 2>&1; then
  echo "本地包规则校验（--package-only，不含 AGC Profile）："
  set +e
  python3 "$SCRIPT_DIR/check-release-acl.py" --artifact "$EXPECTED_ARTIFACT" --package-only
  ACL_STATUS=$?
  set -e
else
  echo "警告：未找到 python3，跳过 check-release-acl.py" >&2
fi

if [[ $ACL_STATUS -ne 0 ]]; then
  echo "构建成功但包/清单规则校验失败（exit ${ACL_STATUS}）。" >&2
  exit 1
fi

echo "临时 ASCII 构建成功。本脚本未安装、未提交、未修改原仓库签名配置；是否需要 AGC/真机确认见 docs/ACL权限说明.md。"
exit 0
