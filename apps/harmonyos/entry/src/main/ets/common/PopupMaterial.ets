import { common } from '@kit.AbilityKit'
import { display, promptAction, UIContext, uiMaterial, window } from '@kit.ArkUI'
import { deviceInfo } from '@kit.BasicServicesKit'

function immersiveAvailable(): boolean {
  if (deviceInfo.sdkApiVersion < 26) return false
  if (deviceInfo.apiAvailable('26.0.0')) {
    try { return uiMaterial.isImmersiveMaterialSupported() } catch (_) { return false }
  }
  return false
}

export function popupPanelMaterial(): SystemUiMaterial | undefined {
  if (deviceInfo.apiAvailable('26.0.0')) {
    if (immersiveAvailable()) {
      try {
        // ArkUI lets apps choose thickness, not the device material level. Ultra-thin favors refraction.
        return new uiMaterial.ImmersiveMaterial({ style: uiMaterial.ImmersiveStyle.ULTRA_THIN, applyShadow: true })
      } catch (_) { return undefined }
    }
  }
  return undefined
}

export function popupScrimColor(): ResourceColor { return $r('app.color.popup_scrim') }
export function popupFallbackBackground(): ResourceColor { return $r('app.color.popup_surface') }

/** Bound the scroll body from the measured full-screen host, not the shrink-wrapped panel. */
export function popupBodyHeight(windowHeight: number): number {
  if (!Number.isFinite(windowHeight) || windowHeight <= 0) return 200
  return Math.max(48, Math.min(420, Math.floor(windowHeight * 0.82 - 150)))
}

/** Readable fallback for complex panels at the app's API 23 target.
 * Native prompt dialogs and toasts keep their own rendering path.
 */
export class PopupPanelSurface implements AttributeModifier<ColumnAttribute> {
  applyNormalAttribute(instance: ColumnAttribute): void {
    instance.borderRadius(24)
    instance.backgroundColor(popupFallbackBackground())
    instance.shadow({ radius: 24, color: '#33000000', offsetY: 8 })
    instance.clip(true)
  }
}

function toastOffset(context: UIContext): number {
  try {
    const d = display.getDefaultDisplaySync()
    const density = d.densityPixels > 0 ? d.densityPixels : 1
    let usable = d.height
    try {
      const ability = context.getHostContext() as common.UIAbilityContext
      const main = ability.windowStage.getMainWindowSync()
      const system = main.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM)
      usable = main.getWindowProperties().windowRect.height - system.topRect.height - system.bottomRect.height
    } catch (_) {}
    return Math.max(0, Math.round(usable / 3 - 18 * density))
  } catch (_) {
    return 0
  }
}

export function showPopupMessage(context: UIContext, message: string): void {
  const options: promptAction.ShowToastOptions = {
    message, duration: 3000, alignment: Alignment.Top, offset: { dx: 0, dy: toastOffset(context) },
  }
  if (deviceInfo.apiAvailable('26.0.0') && immersiveAvailable()) {
    try {
      options.systemMaterial = popupPanelMaterial()
      context.getPromptAction().showToast(options)
      return
    } catch (_) { options.systemMaterial = undefined }
  }
  try { context.getPromptAction().showToast(options) } catch (_) {}
}

/** Keep native semantics. A canceled Promise is never retried as another popup. */
export function showPopupConfirmation(context: UIContext, options: promptAction.ShowDialogOptions):
  Promise<promptAction.ShowDialogSuccessResponse> {
  if (deviceInfo.apiAvailable('26.0.0')) {
    const material = popupPanelMaterial()
    if (material !== undefined) options.systemMaterial = material
  }
  return context.getPromptAction().showDialog(options)
}
