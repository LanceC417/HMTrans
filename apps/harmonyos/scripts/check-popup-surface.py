#!/usr/bin/env python3
"""Guard the documented native modal API and guard against handwritten backplates."""
from pathlib import Path
import json
import re
import sys

root = Path(__file__).resolve().parents[1] / "entry/src/main/ets"
material = (root / "common/PopupMaterial.ets").read_text()
overlays = (root / "components/AppOverlays.ets").read_text()
devices = (root / "components/ConnectionPage.ets").read_text()
index = (root / "pages/Index.ets").read_text()
issues = []
if any(word in material + overlays + devices for word in (
    "showAlertDialog(", "PopupPanelSurface", "PopupPanelGlow", "PopupInnerPlate", "ComponentContent"
)):
    issues.append("App-owned dialogs must not reintroduce a parallel or handwritten shell")
if "prompt.openCustomDialog(popupDialogOptions(" not in overlays:
    issues.append("Use the documented builder/options modal overload and shared shell options")
if "openCustomDialog(" in material or "popupConfirmationBuilder" in material:
    issues.append("Confirmation content must have an owning component, not a detached global builder")
if "ForEach(this.activeConfirmation" not in index or "this.ConfirmationBody(request)" not in index:
    issues.append("Index must own and mount every confirmation")
if any(value not in material for value in (
    "options.systemMaterial = material", "autoCancel: false", "isModal: true",
    "action.reason === DismissReason.TOUCH_OUTSIDE", "Math.min(480",
    "0.88", "options.backgroundColor =",
)):
    issues.append("Native modal contract must preserve shared material, width and dismissal policy")
for name in (
    "InitializationOverlay", "PrivacyConsentOverlay", "PairingOverlay", "PairingConfirmationOverlay",
    "PortEditorOverlay", "CastSettingsOverlay", "NetworkTestResultOverlay", "NetworkDiagnosisOverlay"
):
    block = overlays.split("export struct " + name, 1)[1].split("@ComponentV2", 1)[0]
    if "NativePopupHost({" not in block or name + "({" not in index:
        issues.append(f"{name} is missing a native body or not wired into Index")
if "NativePopupHost({" not in devices or ".bindContentCover(this.showDeviceDetail" in devices:
    issues.append("Device details must use the same modal host")
for theme in ("base", "dark"):
    color_file = root.parent / f"resources/{theme}/element/color.json"
    colors = {item["name"]: item["value"] for item in json.loads(color_file.read_text())["color"]}
    if not re.fullmatch(r"#FF[0-9A-F]{6}", colors["modal_backplate"]):
        issues.append(f"{theme}: native fallback must be opaque")
    tint = colors["modal_glass_tint"]
    if tint != ("#66FFFFFF" if theme == "base" else "#661A1A1A"):
        issues.append(f"{theme}: match the verified native modal palette")
if "popup_reading_surface" in overlays or "READING_GROUP_" in overlays:
    issues.append("Do not add an extra backdrop or wrap the content of the native modal")
for name, fills in (
    ("CastSettingsOverlay", ("cast_modal_option_surface",)),
    ("NetworkDiagnosisOverlay", ("diagnostic_modal_card_surface", "diagnostic_modal_accent_surface")),
    ("NetworkTestResultOverlay", ("diagnostic_modal_card_surface", "diagnostic_modal_accent_surface")),
):
    block = overlays.split("export struct " + name, 1)[1].split("@ComponentV2", 1)[0]
    if not all("app.color." + fill in block for fill in fills) or ".padding(24)" not in block:
        issues.append(f"{name} must adjust existing fills only and retain original spacing")
if issues:
    sys.exit("\n".join(issues))
print("HMTrans native modal hosts, material options and dismissal policy verified")
