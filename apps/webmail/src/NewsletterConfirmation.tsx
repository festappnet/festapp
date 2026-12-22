import { useId } from 'react';
import { dialogBackdrop } from './dialogBackdrop';
import { m } from './paraglide/messages.js';

function openDialog(dialog: HTMLDialogElement | null) {
  if (!dialog) return;
  dialog.showModal();
  return () => dialog.close();
}

export function NewsletterConfirmation({ title, description, action, onDismiss, onConfirm }: {
  title: string; description: string; action: string; onDismiss: () => void; onConfirm: () => void;
}) {
  const titleId = useId();
  const descriptionId = useId();
  return <dialog {...dialogBackdrop} className="panel mail-confirmation"
    aria-labelledby={titleId} aria-describedby={descriptionId} ref={openDialog}
    onCancel={(event) => {
      event.preventDefault();
      event.stopPropagation();
      onDismiss();
    }}>
    <h2 id={titleId}>{title}</h2>
    <p id={descriptionId}>{description}</p>
    <div className="actions">
      <button type="button" autoFocus onClick={onDismiss}>{m.cancel()}</button>
      <button className="primary" type="button" onClick={() => {
        onDismiss();
        onConfirm();
      }}>{action}</button>
    </div>
  </dialog>;
}
