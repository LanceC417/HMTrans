#!/usr/bin/env python3
"""校验 HM互传 build 23 发布包、清单声明与 marketRelease 签名 Profile 的一致性。

规则来源（仓库内可复核）：
- 接收目录使用 DocumentViewPicker(DOWNLOAD).save() 返回的授权目录 URI，
  不再拼接公共 Download 路径，也不再依赖 READ_WRITE_DOWNLOAD_DIRECTORY：
  apps/harmonyos/entry/src/main/ets/services/ReceiveDirectoryService.ets:15-21。
- 清单已不再声明 READ_WRITE_DOWNLOAD_DIRECTORY，仅保留 7 项运行时权限：
  apps/harmonyos/entry/src/main/module.json5:14-43。
- 发布包版本以 AppScope/app.json5 为唯一来源。

检查项：
1. 产物 pack.info 的 versionCode/versionName/bundleName 与 AppScope/app.json5 一致；
2. 产物 module.json 声明 READ_LOCAL_DEVICE_NAME 与 FILE_ACCESS_PERSIST，
   且不得声明 READ_WRITE_DOWNLOAD_DIRECTORY；
3. 产物 deviceTypes 覆盖 phone 与 tablet；
4. marketRelease 指向的 Profile 可读、type=release、bundle-name 一致，
   allowed-acls 覆盖上述两项；Profile 额外 ACL 默认告警，--strict-profile 才失败。

关于 FILE_ACCESS_PERSIST：SDK PermissionDefinitions.json 标注
normal/system_grant；但 v0.3.3/v0.3.4 的 AGC 上传曾因发布 Profile 缺少它
报告 "ACL permission consistency"（work/12、work/13、work/14）。因此发布
Profile 仍要求包含，最终要求以 AGC 控制台核对为准。

退出码：
0 = 通过；
1 = 规则/包/Profile 内容不一致；
2 = 无法本地验证（Profile 缺失、非 release、openssl 不可用），需在 AGC 控制台核对。
"""

import argparse
import io
import json
import re
import subprocess
import sys
import zipfile
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
APP_JSON5 = PROJECT / "AppScope/app.json5"
BUILD_PROFILE = PROJECT / "build-profile.json5"
DEFAULT_APP = PROJECT / "build/outputs/default/harmonyos-default-signed.app"
DEFAULT_HAP = PROJECT / "entry/build/default/outputs/default/entry-default-signed.hap"
SIGNING_CONFIG = "marketRelease"

# module.json5 必须声明的受限权限。
REQUIRED_DECLARED_PERMISSIONS = {
    "ohos.permission.READ_LOCAL_DEVICE_NAME",
    "ohos.permission.FILE_ACCESS_PERSIST",
}
# 发布 Profile 必须覆盖的 ACL；见文件头关于 FILE_ACCESS_PERSIST 的说明。
REQUIRED_PROFILE_ACLS = set(REQUIRED_DECLARED_PERMISSIONS)
# build 23 起已移除，禁止加回清单。
REMOVED_ACL = "ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY"
REQUIRED_DEVICE_TYPES = {"phone", "tablet"}


class VerifyError(Exception):
    """无法本地验证的环境/输入问题。"""


def app_metadata():
    text = APP_JSON5.read_text(encoding="utf-8")

    def grab(pattern):
        match = re.search(pattern, text)
        if match is None:
            raise VerifyError(f"AppScope/app.json5 中找不到版本字段：{pattern}")
        return match.group(1)

    return {
        "bundleName": grab(r'"bundleName"\s*:\s*"([^"]+)"'),
        "versionCode": int(grab(r'"versionCode"\s*:\s*(\d+)')),
        "versionName": grab(r'"versionName"\s*:\s*"([^"]+)"'),
    }


def signing_config_block(text, name):
    """按大括号配平截取指定 name 的 signingConfig 对象。"""
    match = re.search(r'"name"\s*:\s*"%s"' % re.escape(name), text)
    if match is None:
        return None
    start = text.rfind("{", 0, match.start())
    if start < 0:
        return None
    depth = 0
    in_string = False
    escaped = False
    for index in range(start, len(text)):
        char = text[index]
        if in_string:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                in_string = False
            continue
        if char == '"':
            in_string = True
        elif char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


def release_profile_path():
    if not BUILD_PROFILE.is_file():
        raise VerifyError(
            "缺少本地 apps/harmonyos/build-profile.json5（已 gitignore），"
            "无法取得 marketRelease 的 Profile 路径"
        )
    block = signing_config_block(BUILD_PROFILE.read_text(encoding="utf-8"), SIGNING_CONFIG)
    if block is None:
        raise VerifyError(f"build-profile.json5 中找不到 {SIGNING_CONFIG} 签名配置")
    match = re.search(r'"profile"\s*:\s*"([^"]+)"', block)
    if match is None:
        raise VerifyError(f"{SIGNING_CONFIG} 签名配置中没有 profile 路径")
    path = Path(match.group(1)).expanduser()
    return path if path.is_absolute() else PROJECT / path


def read_profile(path):
    try:
        result = subprocess.run(
            ["openssl", "smime", "-inform", "DER", "-verify", "-noverify", "-in", str(path)],
            capture_output=True,
            text=True,
            check=False,
        )
    except FileNotFoundError as error:
        raise VerifyError(f"找不到 openssl，无法解析 Profile：{error}")
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip().splitlines()
        raise VerifyError("openssl 无法解析 Profile：%s" % (detail[-1] if detail else "unknown error"))
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise VerifyError(f"Profile 内容不是合法 JSON：{error}")


def module_facts(module_bytes):
    module = json.loads(module_bytes)["module"]
    permissions = {
        item["name"] for item in module.get("requestPermissions", []) if item.get("name")
    }
    return module, permissions


def read_artifact(path):
    if not path.is_file():
        raise VerifyError(f"发布产物不存在：{path}")
    suffix = path.suffix.lower()
    permissions = set()
    device_types = set()
    hap_count = 0
    if suffix == ".hap":
        with zipfile.ZipFile(path) as hap:
            pack = json.loads(hap.read("pack.info"))
            module, declared = module_facts(hap.read("module.json"))
        permissions |= declared
        device_types |= set(module.get("deviceTypes", []))
        hap_count = 1
    elif suffix == ".app":
        with zipfile.ZipFile(path) as app:
            pack = json.loads(app.read("pack.info"))
            hap_names = [name for name in app.namelist() if name.endswith(".hap")]
            if not hap_names:
                raise VerifyError("APP 包内没有 HAP")
            for hap_name in hap_names:
                with zipfile.ZipFile(io.BytesIO(app.read(hap_name))) as hap:
                    module, declared = module_facts(hap.read("module.json"))
                permissions |= declared
                device_types |= set(module.get("deviceTypes", []))
            hap_count = len(hap_names)
    else:
        raise VerifyError("仅支持 .app 或 .hap 产物")
    summary_app = pack.get("summary", {}).get("app", {})
    version = summary_app.get("version", {})
    return {
        "path": str(path),
        "kind": suffix,
        "hapCount": hap_count,
        "bundleName": summary_app.get("bundleName"),
        "versionCode": version.get("code"),
        "versionName": version.get("name"),
        "permissions": sorted(permissions),
        "deviceTypes": sorted(device_types),
    }


def select_artifact(explicit):
    if explicit:
        return Path(explicit).expanduser()
    # 发布校验以 App 包为准；只有 App 包不存在时才退回已签名 HAP。
    if DEFAULT_APP.is_file():
        return DEFAULT_APP
    if DEFAULT_HAP.is_file():
        return DEFAULT_HAP
    raise VerifyError(
        "未找到已签名发布产物：%s 或 %s" % (DEFAULT_APP, DEFAULT_HAP)
    )


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="校验 build 23 发布包与 marketRelease 签名 Profile 的 ACL 一致性",
    )
    parser.add_argument("--artifact", help="指定 .app 或 .hap；默认优先已签名市场 APP 包")
    parser.add_argument("--profile", help="指定 .p7b Profile；默认读取 build-profile.json5")
    parser.add_argument(
        "--package-only",
        action="store_true",
        help="只校验包与清单规则，跳过签名 Profile（不能作为上传 AGC 的通过依据）",
    )
    parser.add_argument(
        "--allow-debug-profile",
        action="store_true",
        help="Profile 非 release 时仍继续核对 ACL 子集（仅限本地排查）",
    )
    parser.add_argument(
        "--strict-profile",
        action="store_true",
        help="Profile 中的额外 ACL 也视为失败",
    )
    parser.add_argument("--json", action="store_true", help="以 JSON 输出结果")
    args = parser.parse_args(argv)

    errors = []
    warnings = []
    unverified = []
    profile_info = None
    meta = None
    artifact = None
    exit_code = 0

    try:
        meta = app_metadata()
        artifact_path = select_artifact(args.artifact)
        artifact = read_artifact(artifact_path)
    except (OSError, VerifyError, ValueError, KeyError, zipfile.BadZipFile) as error:
        unverified.append(str(error))

    if meta and artifact:
        if artifact["versionCode"] != meta["versionCode"] or artifact["versionName"] != meta["versionName"]:
            errors.append(
                "产物版本 %s(code %s) 与 AppScope/app.json5 的 %s(code %s) 不一致；"
                "发布包需要重新构建（assembleApp），不能作为 build %s 发布产物"
                % (
                    artifact["versionName"],
                    artifact["versionCode"],
                    meta["versionName"],
                    meta["versionCode"],
                    meta["versionCode"],
                )
            )
        if artifact["bundleName"] != meta["bundleName"]:
            errors.append(
                "产物 bundleName %s 与 AppScope/app.json5 的 %s 不一致"
                % (artifact["bundleName"], meta["bundleName"])
            )
        missing_declared = REQUIRED_DECLARED_PERMISSIONS - set(artifact["permissions"])
        if missing_declared:
            errors.append("产物 module.json 未声明必需权限：%s" % ", ".join(sorted(missing_declared)))
        if REMOVED_ACL in artifact["permissions"]:
            errors.append(
                "产物仍声明已废弃权限 %s；build 23 使用 DOWNLOAD Picker 返回的授权目录，"
                "应从 module.json5 删除该声明后重新打包，而不是向 Profile 补 ACL"
                % REMOVED_ACL
            )
        missing_types = REQUIRED_DEVICE_TYPES - set(artifact["deviceTypes"])
        if missing_types:
            errors.append("产物 deviceTypes 缺少：%s" % ", ".join(sorted(missing_types)))

        if not args.package_only:
            try:
                profile_path = Path(args.profile).expanduser() if args.profile else release_profile_path()
                if not profile_path.is_file():
                    raise VerifyError("Profile 文件不存在：%s" % profile_path)
                profile = read_profile(profile_path)
                profile_acls = set(profile.get("acls", {}).get("allowed-acls", []))
                profile_bundle = (profile.get("bundle-info") or {}).get("bundle-name")
                profile_type = profile.get("type")
                profile_info = {
                    "path": str(profile_path),
                    "type": profile_type,
                    "bundleName": profile_bundle,
                    "allowedAcls": sorted(profile_acls),
                }
                if profile_bundle and profile_bundle != meta["bundleName"]:
                    errors.append(
                        "Profile bundle-name %s 与 AppScope/app.json5 的 %s 不一致"
                        % (profile_bundle, meta["bundleName"])
                    )
                missing_profile = REQUIRED_PROFILE_ACLS - profile_acls
                if profile_type == "release":
                    if missing_profile:
                        errors.append(
                            "发布 Profile 缺少 ACL：%s；需在 AGC 申请并重新生成发布 Profile"
                            % ", ".join(sorted(missing_profile))
                        )
                else:
                    message = (
                        "marketRelease 引用的 Profile 类型为 %s（非 release）；本机无法完成发布校验，"
                        "需在 AGC 控制台核对/替换发布 Profile" % (profile_type or "未知")
                    )
                    if args.allow_debug_profile:
                        warnings.append(message + "；--allow-debug-profile 仅用于本地核对 ACL 子集")
                    else:
                        unverified.append(message)
                    if missing_profile:
                        warnings.append(
                            "本地 Profile 缺少 ACL：%s（发布 Profile 仍需包含）"
                            % ", ".join(sorted(missing_profile))
                        )
                extra_acls = profile_acls - REQUIRED_PROFILE_ACLS
                other_extra = extra_acls - {REMOVED_ACL}
                if other_extra:
                    message = "Profile 含额外 ACL：%s" % ", ".join(sorted(other_extra))
                    if args.strict_profile:
                        errors.append(message + "（--strict-profile）")
                    else:
                        warnings.append(message + "；通常不影响安装，--strict-profile 可视为失败")
                if REMOVED_ACL in extra_acls:
                    message = (
                        "Profile 仍含已废弃 ACL %s（包已不声明）；建议在 AGC 控制台确认是否清理"
                        % REMOVED_ACL
                    )
                    if args.strict_profile:
                        errors.append(message + "（--strict-profile）")
                    else:
                        warnings.append(message)
            except (OSError, VerifyError, ValueError, KeyError) as error:
                unverified.append(str(error))

    if errors:
        exit_code = 1
    elif unverified:
        exit_code = 2

    result = {
        "app": meta,
        "artifact": artifact,
        "profile": profile_info,
        "packageOnly": bool(args.package_only),
        "checks": {"errors": errors, "warnings": warnings, "unverified": unverified},
        "exitCode": exit_code,
    }

    if args.json:
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return exit_code

    print("规则来源：entry/src/main/module.json5:14-43、"
          "entry/src/main/ets/services/ReceiveDirectoryService.ets:15-21、AppScope/app.json5")
    if meta:
        print("AppScope 版本：%s (code %s), bundle %s"
              % (meta["versionName"], meta["versionCode"], meta["bundleName"]))
    if artifact:
        print("校验产物：%s（%s，%d 个 HAP）" % (artifact["path"], artifact["kind"], artifact["hapCount"]))
        print("产物版本：%s (code %s), bundle %s"
              % (artifact["versionName"], artifact["versionCode"], artifact["bundleName"]))
        print("产物权限：%s" % (", ".join(artifact["permissions"]) or "无"))
        print("产物 deviceTypes：%s" % (", ".join(artifact["deviceTypes"]) or "无"))
    if profile_info:
        print("Profile：%s" % profile_info["path"])
        print("Profile 类型：%s, bundle %s" % (profile_info["type"], profile_info["bundleName"]))
        print("Profile ACL：%s" % (", ".join(profile_info["allowedAcls"]) or "无"))
    elif args.package_only:
        print("已跳过签名 Profile 校验（--package-only，不能作为上传 AGC 的通过依据）。")

    for message in errors:
        print("错误：%s" % message, file=sys.stderr)
    for message in warnings:
        print("警告：%s" % message, file=sys.stderr)
    for message in unverified:
        print("待确认：%s" % message, file=sys.stderr)

    if exit_code == 0:
        if args.package_only:
            print("包/清单规则校验通过（未校验签名 Profile，不能作为上传 AGC 的通过依据）。")
        elif profile_info and profile_info["type"] == "release":
            print("Release ACL 校验通过：清单、产物与发布 Profile 一致。")
        else:
            print("本地 ACL 子集校验通过（Profile 非 release，不能作为上传 AGC 的通过依据）。")
    elif exit_code == 1:
        print("Release ACL 校验失败：发现 %d 处不一致，见上方错误。" % len(errors), file=sys.stderr)
    else:
        print("Release ACL 校验未完成：包/规则之外仍有无法本地验证的 Profile/AGC 项，需在 AGC 控制台核对。",
              file=sys.stderr)
    return exit_code


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
