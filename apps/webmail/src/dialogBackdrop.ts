import type { MouseEvent, PointerEvent } from 'react';

// Native dialogs retarget backdrop events to the dialog itself. Check the
// bounds too, so pressing the dialog's own padding never dismisses it.
function outsideDialog(event: MouseEvent<HTMLDialogElement>) {
  const dialog = event.currentTarget;
  if (event.target !== dialog) return false;
  const { left, right, top, bottom } = dialog.getBoundingClientRect();
  return event.clientX < left || event.clientX >= right || event.clientY < top || event.clientY >= bottom;
}

const backdropPress = new WeakSet<HTMLDialogElement>();

export const dialogBackdrop = {
  onPointerDown(event: PointerEvent<HTMLDialogElement>) {
    if (!event.isPrimary) return;
    if (event.button === 0 && outsideDialog(event)) backdropPress.add(event.currentTarget);
    else backdropPress.delete(event.currentTarget);
  },
  onPointerCancel(event: PointerEvent<HTMLDialogElement>) {
    if (event.isPrimary) backdropPress.delete(event.currentTarget);
  },
  onClick(event: MouseEvent<HTMLDialogElement>) {
    const dialog = event.currentTarget;
    if (!backdropPress.delete(dialog) || event.detail === 0 || !outsideDialog(event)) return;
    // Use the same cancel event as Escape, including a dialog's veto.
    if (typeof dialog.requestClose === 'function') dialog.requestClose();
    else if (dialog.dispatchEvent(new Event('cancel', { cancelable: true }))) dialog.close();
  },
};
