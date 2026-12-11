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

export function popupModalMaterial(): SystemUiMaterial | undefined {
  if (deviceInfo.sdkApiVersion >= 26 && deviceInfo.apiAvailable('26.0.0')) {
    try {
      if (immersiveAvailable()) {
        return new uiMaterial.ImmersiveMaterial({
          style: uiMaterial.ImmersiveStyle.ULTRA_THIN,
          materialColor: $r('app.color.modal_glass_tint'),
          applyShadow: true,
          interactive: true,
          lightEffect: {}
        });
      }
    } catch (_) {}
  }
  return undefined;
}

export function popupScrimColor(): ResourceColor { return $r('app.color.popup_scrim') }

/** Bound the scroll body from the measured full-screen host, not the shrink-wrapped panel. */
export function popupBodyHeight(windowHeight: number): number {
  if (!Number.isFinite(windowHeight) || windowHeight <= 0) return 200
  return Math.max(48, Math.min(420, Math.floor(windowHeight * 0.82 - 150)))
}

export const POPUP_RADIUS: number = 32;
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

export function popupWindowSize(context: UIContext): SizeOptions {
  try {
    const host = context.getHostContext() as common.UIAbilityContext;
    const bounds = host.windowStage.getMainWindowSync().getWindowProperties().windowRect;
    if (bounds.width > 0 && bounds.height > 0) {
      return { width: Math.min(480, Math.round(context.px2vp(bounds.width) * 0.88)), height: context.px2vp(bounds.height) };
    }
  } catch (_) {}
  return { width: '88%', height: 0 };
}

export function popupDialogOptions(context: UIContext, builder: CustomBuilder,
  onDidDisappear: () => void, allowBack: boolean = true, tryMaterial: boolean = true): promptAction.CustomDialogOptions {
  const size = popupWindowSize(context);
  const options: promptAction.CustomDialogOptions = {
    builder, isModal: true, autoCancel: false,
    alignment: DialogAlignment.Center, maskColor: '#66000000',
    width: typeof size.width === 'number' ? size.width : '88%',
    cornerRadius: POPUP_RADIUS,
    onWillDismiss: (action: DismissDialogAction) => {
      if (action.reason === DismissReason.TOUCH_OUTSIDE || !allowBack) return;
      action.dismiss();
    },
    onDidDisappear,
  };
  if (tryMaterial && deviceInfo.apiAvailable('26.0.0')) {
    const material = popupModalMaterial();
    if (material !== undefined) {
      options.systemMaterial = material;
      return options;
    }
  }
  options.backgroundColor = $r('app.color.modal_backplate');
  options.backgroundBlurStyle = BlurStyle.NONE;
  return options;
}

@Builder
function popupConfirmButton(button: promptAction.Button, index: number, choose: (index: number) => void) {
  Button({ type: ButtonType.Normal }) {
    Text(button.text)
      .width('100%').textAlign(TextAlign.Center).fontSize(15).fontWeight(FontWeight.Medium)
      .fontColor(button.color).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
  }
  .width('100%').constraintSize({ minHeight: 48 }).padding({ left: 4, right: 4 })
  .buttonStyle(ButtonStyleMode.TEXTUAL).backgroundColor(Color.Transparent).borderRadius(12)
  .onClick(() => choose(index))
}

@Builder
function popupConfirmationPanel(options: promptAction.ShowDialogOptions, bodyMaxHeight: number, choose: (index: number) => void) {
  Column({ space: 14 }) {
    if (options.title !== undefined) {
      Text(options.title).width('100%').textAlign(TextAlign.Center).fontSize(17)
        .fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
    }
    if (options.message !== undefined && options.message !== '') {
      Scroll() {
        Text(options.message).width('100%').textAlign(TextAlign.Center).fontSize(13)
          .fontColor($r('app.color.text_secondary'))
      }
      .width('100%').constraintSize({ maxHeight: bodyMaxHeight }).scrollBar(BarState.Auto)
    }
    if ((options.buttons ?? []).length > 2) {
      Column() {
        ForEach(options.buttons ?? [], (button: promptAction.Button, index: number) => {
          Row() { popupConfirmButton(button, index, choose) }.width('100%')
        }, (_button: promptAction.Button, index: number) => String(index))
      }.width('100%')
    } else {
      Row({ space: 12 }) {
        ForEach(options.buttons ?? [], (button: promptAction.Button, index: number) => {
          if (index > 0) {
            Divider().vertical(true).height(20).strokeWidth(0.5)
              .color($r('app.color.text_secondary')).opacity(0.35).hitTestBehavior(HitTestMode.None)
          }
          Row() { popupConfirmButton(button, index, choose) }.layoutWeight(1)
        }, (_button: promptAction.Button, index: number) => String(index))
      }.width('100%')
    }
  }
  .width('100%').padding(24)
}

@ComponentV2
export struct PopupConfirmationPanel {
  @Param options: promptAction.ShowDialogOptions = {};
  @Param bodyMaxHeight: number = 200;
  @Param choose: (index: number) => void = (_index: number) => {};

  build() {
    popupConfirmationPanel(this.options, this.bodyMaxHeight, this.choose)
  }
}
