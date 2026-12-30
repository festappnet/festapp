import { MailSelect } from './MailSelect';
import { createPortal } from 'react-dom';
import { MailIcon } from './MailIcon';
import { mailStorage } from './mobileFestapp';
import { openDraftRecoverySlot } from './draftRecoverySlot';
import { MailError, useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';
import { Image } from '@tiptap/extension-image';
import { useEditor } from '@tiptap/react';
import { richPaste } from './richPaste';
import { RichTextEditor } from './RichTextEditor';
import StarterKit from '@tiptap/starter-kit';
import { useCallback, useEffect, useId, useLayoutEffect, useRef, useState, type FormEvent, type KeyboardEvent, type ReactNode, type RefObject } from 'react';
import { isEditableDraft, MAX_ATTACHMENT_BYTES, MAX_ATTACHMENTS, type MailApi, type Mailbox, type Message } from './api';
import { asDataUrl, bindHtmlSourceSignature, composedHtmlSource, composedMarkup, draftMarkup, hasHtmlSourceContent, htmlSourceImage, needsHtmlSource, pendingSignatureImage, splitReply, textMarkup } from './markup';
import { MessageFrame } from './MessageFrame';
import { RecipientInput } from './RecipientInput';
import { ScheduleSendPanel } from './ScheduleSendPanel';
import { resolveScheduleTimeZone } from './scheduleTime';
import { imageContentType } from './raster';
import { signatureFile, signatureImageAttribute } from './signature';
import type { DraftMode, OpenDraftMode } from './draftWindows';
import { parseRecipients, recipientFields, recipientIssue, validRecipient, type RecipientField, type RecipientIssue } from './recipients';

const LocalImage = Image.extend({
  addAttributes() {
    return { ...this.parent?.(), attachmentId: {
      default: null,
      parseHTML: (element: HTMLElement) => element.getAttribute('data-attachment-id'),
      renderHTML: (attributes: { attachmentId?: string }) => attributes.attachmentId ? { 'data-attachment-id': attributes.attachmentId } : {},
    }, signatureImage: {
      default: null,
      parseHTML: (element: HTMLElement) => element.getAttribute(signatureImageAttribute),
      renderHTML: (attributes: { signatureImage?: string }) => attributes.signatureImage === '1' ? { [signatureImageAttribute]: '1' } : {},
    } };
  },
});

type Conflict = { conflict: true; current: Message | null };
type Recovery = Message & { discardRevision?: number };
type UploadPlacement = 'attachment' | 'inline' | 'body-drop';
type Props = {
  api: MailApi; mailbox: Mailbox; initial: Message; userId: string; close: (submitted?: Message, localOnly?: boolean) => void;
  refreshSenderPermissions: () => Promise<void>;
  mode: DraftMode; restoreMode: OpenDraftMode; modalTitleId?: string; visible: boolean; modeChanged: (mode: DraftMode) => void;
  markPersisted: () => void;
  inlineSlot: RefObject<HTMLDivElement | null>; draftTray: RefObject<HTMLDivElement | null>;
  mobile: boolean; timeZone?: string;
};
const recoveryEpochs = new Map<string, number>();
const noRecipientQueries = { to: '', cc: '', bcc: '' };

export function recoveryKey(userId: string, mailboxId: string, id: string) {
  return `festapp-mail/recovery/${userId}/${mailboxId}/${id}`;
}

function readRecovery(key: string) {
  try { return parseRecovery(mailStorage().getItem(key)); }
  catch { return null; }
}

function parseRecovery(raw: string | null) {
  try { return JSON.parse(raw || 'null') as Recovery | null; }
  catch { return null; }
}

export function readDraftRecovery(userId: string, mailboxId: string, id: string) {
  const recovery = readRecovery(recoveryKey(userId, mailboxId, id));
  return recovery?.id === id && recovery.mailboxId === mailboxId && recovery.folder === 'drafts' ? recovery : null;
}

export function recoveries(userId: string, mailboxId: string) {
  const prefix = recoveryKey(userId, mailboxId, '');
  return mailStorage().keys().filter((key) => key.startsWith(prefix)).map(readRecovery)
    .filter((message): message is Message => Boolean(message?.id && message.mailboxId === mailboxId));
}

export function clearRecoveries(userId: string) {
  recoveryEpochs.set(userId, (recoveryEpochs.get(userId) ?? 0) + 1);
  const prefix = `festapp-mail/recovery/${userId}/`;
  for (const key of mailStorage().keys()) if (key.startsWith(prefix)) mailStorage().removeItem(key);
}

export function Composer({ inlineSlot, draftTray, api, mailbox, initial, userId, close, refreshSenderPermissions, mode, restoreMode, modalTitleId, visible, modeChanged, markPersisted, mobile, timeZone }: Props) {
  const [recovery] = useState(() => openDraftRecoverySlot(recoveryKey(userId, mailbox.id, initial.id)));
  const [restored] = useState(() => parseRecovery(recovery.initial));
  const [draft, setDraft] = useState<Message>(() => {
    if (!restored) return initial;
    const { discardRevision: _discardRevision, ...message } = restored;
    return message;
  });
  const [parts, setParts] = useState(() => splitReply(draft));
  const [htmlSource, setHtmlSource] = useState<string | null>(() => needsHtmlSource(parts.body.html) ? parts.body.html : null);
  const editingHtml = htmlSource !== null;
  const [htmlModeNotice, setHtmlModeNotice] = useState(false);
  // Preview the draft that will be saved, keeping editable source and quotes separate.
  const previewBody = editingHtml ? splitReply(draft).body : null;
  const htmlInput = useRef<HTMLTextAreaElement>(null);
  const latest = useRef(draft);
  const revision = useRef(draft.revision);
  const [status, setStatus] = useNotice(restored ? m.restored : undefined);
  const [error, setError, reportError] = useNotice();
  const [conflict, setConflict] = useState<Message | null>(null);
  const [missingDraft, setMissingDraft] = useState(false);
  const [uploading, setUploading] = useState(false);
  const [sending, setSending] = useState(false);
  const [closing, setClosing] = useState(false);
  const discardConfirmationOpen = useRef(false);
  const [confirmingDiscard, setConfirmingDiscard] = useState(false);
  const [discarding, setDiscarding] = useState(false);
  const discardRevision = useRef(restored?.discardRevision ?? null);
  const [discardUncertain, setDiscardUncertain] = useState(discardRevision.current !== null);
  const discardLabel = discardUncertain ? m.retryDiscardDraft() : m.discardDraft();
  const terminal = useRef<'sending' | 'closing' | 'discarding' | 'copying' | null>(null);
  const [copying, setCopying] = useState(false);
  const attemptedSave = useRef(Boolean(restored || initial.revision > 0));
  const discardButton = useRef<HTMLButtonElement>(null);
  const cancelDiscardButton = useRef<HTMLButtonElement>(null);
  const fieldsDisabled = sending || closing || copying || discarding || discardUncertain || confirmingDiscard;
  const [scheduled, setScheduled] = useState<Date | null>(null);
  const [scheduleOpen, setScheduleOpen] = useState(false);
  const [scheduleExpired, setScheduleExpired] = useState(false);
  const [formattingOpen, setFormattingOpen] = useState(false);
  const [recipientQueries, setRecipientQueries] = useState(noRecipientQueries);
  const currentQueries = useRef(noRecipientQueries);
  const [recipientIssues, setRecipientIssues] = useState<Partial<Record<RecipientField, RecipientIssue>>>({});
  const recipientInputs = useRef<Partial<Record<RecipientField, HTMLInputElement | null>>>({});
  const [extraRecipients, setExtraRecipients] = useState(Boolean(draft.cc.length || draft.bcc.length));
  const pending = useRef<Promise<void> | null>(null);
  const initialWork = initial.revision === 0 && !initial.replyToId && Boolean(initial.subject ||
    initial.to.length || initial.cc.length || initial.bcc.length || initial.attachments.length);
  const dirty = useRef(Boolean(restored) || initialWork);
  const uploadInProgress = useRef(false);
  const uploadAction = useRef<(files: File[], placement: UploadPlacement, position?: number) => Promise<void>>(async () => {});
  const [imagePreviews, setImagePreviews] = useState(() => new Map<string, string>());
  function rememberImage(cid: string, src: string) {
    setImagePreviews((images) => new Map(images).set(cid, src));
  }
  const fileInput = useRef<HTMLInputElement>(null);
  const localHeadingId = useId();
  const headingId = modalTitleId ?? localHeadingId;
  const bodyId = useId();
  const envelopeId = useId();
  const formattingId = useId();
  const htmlEditorId = useId();
  const scheduleId = useId();
  const formatToolbar = useRef<HTMLDivElement>(null);
  const scheduleArea = useRef<HTMLDivElement>(null);
  const scheduleToggle = useRef<HTMLButtonElement>(null);
  const heading = useRef<HTMLHeadingElement>(null);
  const restore = useRef<HTMLButtonElement>(null);
  const lastBodyFocus = useRef<HTMLElement | null>(null);
  const minimized = mode === 'minimized';
  // The saved mode belongs to the conversation. Only the portal placement changes on phones.
  const inline = mode === 'inline' && !mobile;
  const [envelopeOpen, setEnvelopeOpen] = useState(false);
  // Keep the portal destination stable so moving a reply preserves the editor,
  // its undo stack, pending uploads and the single autosave lifecycle.
  const [host] = useState(() => document.createElement('div'));
  useLayoutEffect(() => {
    const target = inline ? inlineSlot.current : draftTray.current;
    target?.appendChild(host);
    return () => host.remove();
  }, [host, inline, inlineSlot, draftTray]);
  useLayoutEffect(() => {
    host.classList.toggle('tray-item', minimized && visible);
  }, [host, minimized, visible]);
  const title = draft.subject || m.newMessage();
  const canSendFrom = mailbox.sendAs.includes(draft.from);
  const sendDisabled = uploading || fieldsDisabled || Boolean(conflict) || missingDraft || !canSendFrom;
  const hasRecipient = recipientFields.some((field) => draft[field].length);
  const needsRecipient = !hasRecipient && !recipientFields.some((field) => recipientQueries[field].trim());
  const envelopeRequired = !hasRecipient;
  const showEnvelope = !inline || envelopeOpen || envelopeRequired;
  const showScheduleSummary = !scheduleOpen && scheduled !== null;
  const resizeLabel = mode === 'expanded' ? m.restoreNamedDraft({ subject: title }) : m.expandNamedDraft({ subject: title });
  const mounted = useRef(false);
  const [recoveryEpoch] = useState(() => recoveryEpochs.get(userId) ?? 0);

  const closeSchedule = useCallback((restoreFocus: boolean) => {
    setScheduleOpen(false);
    setScheduled(null);
    setScheduleExpired(false);
    if (restoreFocus) scheduleToggle.current?.focus();
  }, []);

  useEffect(() => {
    if (!scheduleOpen || !visible || minimized || sending) return;
    function dismissSchedule(event: MouseEvent) {
      const target = event.target;
      if (!(target instanceof Node) ||
          scheduleArea.current?.contains(target) ||
          scheduleToggle.current?.contains(target)) return;
      closeSchedule(false);
    }

    document.addEventListener('click', dismissSchedule, true);
    return () => document.removeEventListener('click', dismissSchedule, true);
  }, [closeSchedule, minimized, scheduleOpen, sending, visible]);

  function backup(snapshot: Recovery) {
    if (!recovery.write(JSON.stringify(snapshot))) throw new MailError(m.backupFailed);
  }

  useLayoutEffect(() => {
    mounted.current = true;
    if (initialWork && !restored) {
      try { backup(latest.current); }
      catch { setError(m.backupFailed); }
    }
    return () => { mounted.current = false; };
  }, []);

  function isActive() {
    return mounted.current && (recoveryEpochs.get(userId) ?? 0) === recoveryEpoch;
  }

  useLayoutEffect(() => {
    if (!visible || minimized) return;
    const previous = lastBodyFocus.current;
    const target = previous?.isConnected && !previous.matches(':disabled') ? previous :
      initial.subject || initial.text ? heading.current : recipientInputs.current.to;
    target?.focus({ preventScroll: true });
    if (inline) host.scrollIntoView({ block: 'nearest' });
  }, [visible, minimized, inline, host, modalTitleId, initial.subject, initial.text]);

  function update(partial: Partial<Message>) {
    if (!isActive() || terminal.current === 'copying' || terminal.current === 'discarding' || discardRevision.current !== null) return;
    const next = { ...latest.current, ...partial, revision: revision.current };
    latest.current = next;
    dirty.current = true;
    try { backup(next); }
    catch { setError(m.backupFailed); }
    setDraft(next);
    setStatus(m.pendingSave);
  }

  function changeRecipientQuery(field: RecipientField, text: string) {
    if (inline && text) setEnvelopeOpen(true);
    const next = { ...currentQueries.current, [field]: text };
    currentQueries.current = next;
    setRecipientQueries(next);
    setRecipientIssues((current) => current[field] ? { ...current, [field]: undefined } : current);
  }

  function addRecipients(field: RecipientField, text: string) {
    if (!isActive()) return false;
    const addresses = parseRecipients(text);
    const issue = addresses ? recipientIssue(recipientFields.flatMap((item) => latest.current[item]), addresses) : 'invalid';
    if (!addresses || issue) {
      setRecipientIssues((current) => ({ ...current, [field]: issue }));
      return false;
    }
    changeRecipientQuery(field, '');
    update({ [field]: [...latest.current[field], ...addresses] });
    return true;
  }

  function finishRecipientQueries() {
    for (const field of recipientFields) {
      const current = currentQueries.current[field];
      if (current.trim() && !addRecipients(field, current)) {
        if (minimized) modeChanged(restoreMode);
        requestAnimationFrame(() => recipientInputs.current[field]?.focus());
        return false;
      }
    }
    return true;
  }

  function recipientEditor(field: RecipientField, label: string, labelAction?: ReactNode) {
    return <RecipientInput key={field} label={label} labelAction={labelAction} value={draft[field]} query={recipientQueries[field]}
      api={api} mailboxId={mailbox.id} recipients={recipientFields.flatMap((item) => draft[item])} issue={recipientIssues[field]}
      bindInput={(element) => { recipientInputs.current[field] = element; }} commit={(text) => addRecipients(field, text)}
      changeQuery={(text) => changeRecipientQuery(field, text)}
      remove={(index) => update({ [field]: latest.current[field].filter((_, item) => item !== index) })} />;
  }

  function editBody(html: string, text: string, attachments = latest.current.attachments, quote = parts.quote) {
    update({
      attachments,
      html: composedMarkup(html, attachments) + (quote?.html ?? ''),
      text: text + (quote?.text ?? ''),
    });
  }

  function editHtmlSource(source: string, attachments = latest.current.attachments, quote = parts.quote) {
    const body = composedHtmlSource(source, attachments);
    const html = body.html + (quote?.html ?? '');
    const text = body.text + (quote?.text ?? '');
    if (html !== latest.current.html || text !== latest.current.text || attachments !== latest.current.attachments) {
      update({ attachments, html, text });
    }
    return body.html;
  }

  const editor = useEditor({
    immediatelyRender: false,
    extensions: [StarterKit.configure({ link: { openOnClick: false } }), LocalImage.configure({ allowBase64: true })],
    content: htmlSource !== null ? '' : parts.body.html ? draftMarkup(parts.body.html, imagePreviews) : textMarkup(parts.body.text),
    editorProps: {
      attributes: { 'aria-label': m.messageBody() },
      // The visual fallback also parses clipboard HTML. Resolve only known
      // inline attachments there, never remote image sources.
      transformPastedHTML: (html) => draftMarkup(html, imagePreviews),
      handleDOMEvents: {
        paste(view, event) {
          const pasted = richPaste(view, event);
          if (pasted === null) return false;
          setHtmlSource(editHtmlSource(pasted));
          setHtmlModeNotice(true);
          requestAnimationFrame(() => htmlInput.current?.focus());
          return true;
        },
      },
      handlePaste(_view, event) {
        const images = Array.from(event.clipboardData?.files ?? []).filter((file) => file.type.startsWith('image/'));
        if (!images.length) return false;
        void uploadAction.current(images, 'inline');
        return true;
      },
    },
    onUpdate({ editor: body }) {
      editBody(body.getHTML(), body.getText());
    },
  });

  function toggleHtmlEditor() {
    if (!editor || editor.isDestroyed || fieldsDisabled || uploadInProgress.current) return;
    const { body } = splitReply(latest.current);
    if (htmlSource === null) {
      setHtmlSource(body.html || textMarkup(body.text));
      requestAnimationFrame(() => htmlInput.current?.focus());
      return;
    }
    if (needsHtmlSource(body.html)) {
      setHtmlModeNotice(true);
      htmlInput.current?.focus();
      return;
    }
    const rich = body.html ? draftMarkup(body.html, imagePreviews) : textMarkup(body.text);
    if (rich !== editor.getHTML()) editor.commands.setContent(rich, { emitUpdate: false });
    setHtmlSource(null);
    setHtmlModeNotice(false);
    requestAnimationFrame(() => { if (!editor.isDestroyed) editor.commands.focus(); });
  }

  useEffect(() => {
    if (editor && !editingHtml && initial.replyToId && !initial.revision && !restored && !lastBodyFocus.current && visible && !minimized) {
      editor.commands.focus('start');
    }
  }, [editor, editingHtml, initial.replyToId, initial.revision, restored, visible, minimized]);

  useEffect(() => {
    editor?.setEditable(!fieldsDisabled && !editingHtml, false);
  }, [editor, fieldsDisabled, editingHtml]);

  useEffect(() => {
    if (!editor) return;
    let active = true;
    for (const { id, cid } of draft.attachments) {
      if (!cid || imagePreviews.has(cid)) continue;
      void api.attachment(mailbox.id, draft.id, id, true).then(asDataUrl).then((src) => {
        if (!active || editor.isDestroyed) return;
        rememberImage(cid, src);
        if (editingHtml) return;
        const transaction = editor.state.tr;
        editor.state.doc.descendants((node, pos) => {
          if (node.type.name === 'image' && node.attrs.attachmentId === id) {
            transaction.setNodeMarkup(pos, undefined, { ...node.attrs, src });
          }
        });
        if (transaction.docChanged) editor.view.dispatch(transaction.setMeta('preventUpdate', true).setMeta('addToHistory', false));
      }).catch(() => { if (active) setError(m.imagesUnavailable); });
    }
    return () => { active = false; };
  }, [api, editor, editingHtml, mailbox.id, draft.id, draft.attachments]);

  useEffect(() => {
    uploadAction.current = async (files, placement, position) => {
      if (!files.length || uploadInProgress.current || fieldsDisabled || discardConfirmationOpen.current || terminal.current || !isActive()) return;
      const attachments = [...latest.current.attachments, ...files];
      if (attachments.length > MAX_ATTACHMENTS || attachments.reduce((total, file) => total + file.size, 0) > MAX_ATTACHMENT_BYTES) {
        setError(m.attachmentLimit);
        return;
      }
      setError();
      uploadInProgress.current = true;
      setUploading(true);
      let insertionDocument = editor?.state.doc;
      let nextPosition = position;
      let nextSource = htmlSource;
      let sourcePosition = htmlInput.current?.selectionStart ?? htmlSource?.length ?? 0;
      try {
        for (const file of files) {
          if (!isActive()) return;
          const inline = placement === 'inline' || (placement === 'body-drop'
            && Boolean(imageContentType(new Uint8Array(await file.slice(0, 12).arrayBuffer()))));
          if (!isActive()) return;
          const attachment = await api.upload(mailbox.id, file, inline);
          if (!isActive()) return;
          const url = inline && attachment.cid ? await asDataUrl(file.slice(0, file.size, attachment.type)) : undefined;
          if (!isActive()) return;
          if (url && attachment.cid) rememberImage(attachment.cid, url);
          if (inline && nextSource !== null && attachment.cid) {
            const image = htmlSourceImage(attachment);
            nextSource = nextSource.slice(0, sourcePosition) + image + nextSource.slice(sourcePosition);
            sourcePosition += image.length;
            setHtmlSource(nextSource);
            editHtmlSource(nextSource, [...latest.current.attachments, attachment]);
            continue;
          }
          update({ attachments: [...latest.current.attachments, attachment] });
          if (url && editor && !editor.isDestroyed) {
            const at = editor.state.doc === insertionDocument ? nextPosition ?? editor.state.selection.to : editor.state.selection.to;
            editor.commands.insertContentAt(at, { type: 'image', attrs: { src: url, alt: attachment.name, attachmentId: attachment.id } });
            insertionDocument = editor.state.doc;
            nextPosition = editor.state.selection.to;
          }
        }
      } catch (reason) { reportError(reason); }
      finally {
        uploadInProgress.current = false;
        setUploading(false);
        if (nextSource !== htmlSource) requestAnimationFrame(() => {
          htmlInput.current?.focus();
          htmlInput.current?.setSelectionRange(sourcePosition, sourcePosition);
        });
      }
    };
  });

  async function changeDraft<T>(action: 'save' | 'send', data: object) {
    try { return await api.call<T>(action, data); }
    catch (reason) {
      if (reason instanceof MailError && reason.translate === m.senderUnavailable) void refreshSenderPermissions();
      throw reason;
    }
  }

  const save = async (forDiscard = false): Promise<void> => {
    const discardBlocksSave = () => discardRevision.current !== null || (!forDiscard && (discardConfirmationOpen.current || terminal.current === 'discarding'));
    if (discardBlocksSave()) return;
    if (pending.current) await pending.current;
    if (!isActive() || !dirty.current || conflict || missingDraft || discardBlocksSave()) return;
    const snapshot = latest.current;
    attemptedSave.current = true;
    const task = (async () => {
      setStatus(m.saving);
      const result = await changeDraft<Message | Conflict>('save', { ...snapshot, revision: revision.current });
      if (!isActive()) return;
      if ('conflict' in result) {
        setConflict(result.current);
        setMissingDraft(!isEditableDraft(result.current));
        setStatus(m.draftChanged);
        throw new MailError(m.chooseDraft);
      }
      revision.current = result.revision;
      markPersisted();
      if (latest.current === snapshot) {
        dirty.current = false;
        try { recovery.clear(); } catch { /* The server has saved the draft. */ }
        setStatus(m.saved);
      } else {
        try { backup({ ...latest.current, revision: revision.current }); }
        catch { /* The editor retains the pending changes. */ }
        setStatus(m.pendingSave);
      }
    })();
    pending.current = task;
    try { await task; }
    finally { if (pending.current === task) pending.current = null; }
  };

  useEffect(() => {
    if (!dirty.current || conflict || missingDraft || sending || confirmingDiscard || discarding || discardUncertain || !canSendFrom) return;
    const synchronize = () => { void save().catch(() => setStatus(m.changesPending)); };
    const timer = window.setTimeout(synchronize, 650);
    window.addEventListener('online', synchronize);
    return () => { window.clearTimeout(timer); window.removeEventListener('online', synchronize); };
  }, [draft, conflict, missingDraft, sending, confirmingDiscard, discarding, discardUncertain, canSendFrom]);

  function submit(event: FormEvent) {
    event.preventDefault();
    if (sendDisabled || scheduleOpen) return;
    if (scheduled) setScheduleOpen(true);
    else void send(null);
  }

  async function attachSignatureImage() {
    const signature = pendingSignatureImage(latest.current.html);
    if (!signature) return;
    if (htmlSource === null && (!editor || editor.isDestroyed)) throw new MailError(m.imagesUnavailable);
    const files = latest.current.attachments;
    if (files.length >= MAX_ATTACHMENTS ||
        files.reduce((total, file) => total + file.size, signature.data.bytes.length) > MAX_ATTACHMENT_BYTES) {
      throw new MailError(m.attachmentLimit);
    }
    const attachment = await api.upload(mailbox.id, signatureFile(signature.data, signature.alt), true);
    if (!isActive()) return;
    if (!attachment.cid) throw new MailError(m.uploadFailed);
    rememberImage(attachment.cid, signature.src);
    if (htmlSource !== null) {
      const { body } = splitReply(latest.current);
      const html = bindHtmlSourceSignature(body.html, attachment);
      if (html === null) throw new MailError(m.imagesUnavailable);
      setHtmlSource(editHtmlSource(html, [...files, attachment]));
      return;
    }
    if (!editor || editor.isDestroyed) throw new MailError(m.imagesUnavailable);
    const transaction = editor.state.tr;
    editor.state.doc.descendants((node, pos) => {
      if (node.type.name === 'image' && node.attrs.signatureImage === '1' && node.attrs.src === signature.src) {
        transaction.setNodeMarkup(pos, undefined, { ...node.attrs, signatureImage: null, attachmentId: attachment.id });
      }
    });
    if (!transaction.docChanged) throw new MailError(m.imagesUnavailable);
    editor.view.dispatch(transaction.setMeta('preventUpdate', true).setMeta('addToHistory', false));
    editBody(editor.getHTML(), editor.getText(), [...files, attachment]);
  }

  async function send(sendAt: Date | null) {
    if (terminal.current || uploadInProgress.current || confirmingDiscard || discardRevision.current !== null || conflict || missingDraft ||
        !canSendFrom) return;
    if (sendAt && sendAt.getTime() <= Date.now()) {
      setScheduleExpired(true);
      return;
    }
    if (!finishRecipientQueries()) {
      if (sendAt) setScheduleOpen(false);
      return;
    }
    const { from, to, cc, bcc } = latest.current;
    const recipients = [...to, ...cc, ...bcc];
    if (sendAt && recipients.length === 0) {
      setScheduleOpen(false);
      requestAnimationFrame(() => recipientInputs.current.to?.focus());
      return;
    }
    terminal.current = 'sending';
    setSending(true);
    setError();
    try {
      if (!from || recipients.length === 0) throw new MailError(m.missingRecipients);
      const issue = recipientIssue(recipients);
      if (issue === 'limit') throw new MailError(m.recipientLimit);
      if (issue === 'duplicate') throw new MailError(m.recipientDuplicate);
      if (!recipients.every(validRecipient)) throw new MailError(m.recipientInvalid);
      await attachSignatureImage();
      if (!isActive()) return;
      if (revision.current === 0) dirty.current = true;
      await save();
      if (!isActive()) return;
      const submitted = await changeDraft<Message>('send', { mailboxId: mailbox.id, id: initial.id, revision: revision.current,
        ...(sendAt ? { sendAt: sendAt.toISOString() } : {}) });
      if (!isActive()) return;
      try { recovery.clear(); } catch { /* The send is durable. */ }
      close(submitted);
    } catch (reason) { reportError(reason); }
    finally { terminal.current = null; setSending(false); }
  }

  async function saveCopy(content: Message) {
    if (terminal.current || uploadInProgress.current || discardRevision.current !== null) throw new MailError(m.copyFailed);
    terminal.current = 'copying';
    setCopying(true);
    try {
      const result = await api.call<Message | Conflict>('save', { ...content, id: crypto.randomUUID(), revision: 0 });
      if ('conflict' in result) throw new MailError(m.copyFailed);
    } finally {
      terminal.current = null;
      setCopying(false);
      requestAnimationFrame(() => {
        if (isActive() && document.activeElement === document.body && !editor?.isDestroyed) {
          editor?.view.dom.focus({ preventScroll: true });
        }
      });
    }
  }

  async function chooseVersion(useLocal: boolean) {
    if (!conflict || missingDraft) return;
    try {
      await saveCopy(useLocal ? conflict : latest.current);
      if (!isActive()) return;
      revision.current = conflict.revision;
      if (useLocal) update({ revision: conflict.revision });
      else {
        latest.current = conflict;
        setDraft(conflict);
        currentQueries.current = noRecipientQueries;
        setRecipientQueries(noRecipientQueries);
        setRecipientIssues({});
        if (conflict.cc.length || conflict.bcc.length) setExtraRecipients(true);
        dirty.current = false;
        try { recovery.clear(); } catch { /* The server version is available. */ }
        const server = splitReply(conflict);
        setParts(server);
        const useHtml = htmlSource !== null || needsHtmlSource(server.body.html);
        setHtmlSource(useHtml ? server.body.html || textMarkup(server.body.text) : null);
        setHtmlModeNotice(false);
        if (!useHtml) editor?.commands.setContent(server.body.html ? draftMarkup(server.body.html, imagePreviews) : textMarkup(server.body.text), { emitUpdate: false });
        setStatus(m.saved);
      }
      setError();
      setConflict(null);
    } catch (reason) { reportError(reason); }
  }

  async function saveAndClose() {
    if (uploadInProgress.current || terminal.current || discardRevision.current !== null || !finishRecipientQueries()) return;
    if (dirty.current && (conflict || missingDraft)) {
      if (minimized) modeChanged(restoreMode);
      setError(m.chooseDraft);
      return;
    }
    terminal.current = 'closing';
    setClosing(true);
    try {
      if (!canSendFrom && dirty.current) {
        try { await pending.current; } catch { /* The local copy is required if the server save failed. */ }
        if (!isActive()) return;
        // The backup slot's ownership check keeps a newer copy from another tab safe.
        if (dirty.current) backup({ ...latest.current, revision: revision.current });
        close(undefined, dirty.current);
      } else {
        await save();
        if (isActive()) close();
      }
    }
    catch (reason) { if (minimized) modeChanged(restoreMode); reportError(reason); }
    finally { terminal.current = null; setClosing(false); }
  }

  useLayoutEffect(() => {
    if (confirmingDiscard) cancelDiscardButton.current?.focus();
  }, [confirmingDiscard]);

  function cancelDiscard() {
    discardConfirmationOpen.current = false;
    setConfirmingDiscard(false);
    requestAnimationFrame(() => discardButton.current?.focus({ preventScroll: true }));
  }

  function isEmptyNewDraft() {
    const { subject, text, html, attachments, replyToId } = latest.current;
    return !attemptedSave.current && !replyToId && !scheduled &&
      !subject.trim() && !attachments.length &&
      !recipientFields.some((field) => latest.current[field].length || currentQueries.current[field].trim()) &&
      (editingHtml ? !text.trim() && !hasHtmlSourceContent(html) : (editor?.isEmpty ?? (!text.trim() && !html)));
  }

  async function discard() {
    if (terminal.current || uploadInProgress.current || conflict || missingDraft || !isActive()) return;
    terminal.current = 'discarding';
    setDiscarding(true);
    discardConfirmationOpen.current = false;
    setConfirmingDiscard(false);
    setError();
    try {
      if (pending.current) await pending.current;
      if (!isActive()) return;
      if (!attemptedSave.current) {
        recovery.clear();
        close();
        return;
      }
      if (discardRevision.current === null) {
        if (dirty.current && !canSendFrom) throw new MailError(m.permissionDenied);
        await save(true);
        if (!isActive()) return;
        const expected = revision.current;
        if (expected < 1) throw new MailError(m.changesPending);
        backup({ ...latest.current, revision: expected, discardRevision: expected });
        discardRevision.current = expected;
      }
      const result = await api.call<{ ok: true } | Conflict>('discard_draft', {
        mailboxId: mailbox.id, id: initial.id, revision: discardRevision.current,
      });
      if (!isActive()) return;
      if ('conflict' in result) {
        discardRevision.current = null;
        setDiscardUncertain(false);
        setMissingDraft(!isEditableDraft(result.current));
        setConflict(result.current);
        dirty.current = true;
        setStatus(m.draftChanged);
        setError(m.chooseDraft);
        try { backup({ ...latest.current, revision: revision.current }); }
        catch { /* The editor retains the recovery in memory. */ }
        return;
      }
      dirty.current = false;
      try { recovery.clear(); } catch { /* The server has moved the draft durably. */ }
      close();
    } catch (reason) {
      if (!isActive()) return;
      if (discardRevision.current !== null && reason instanceof MailError && reason.translate === m.permissionDenied) {
        discardRevision.current = null;
        setDiscardUncertain(false);
        try {
          if (dirty.current) backup({ ...latest.current, revision: revision.current });
          else recovery.clear();
        } catch { /* The editor retains the recovery in memory. */ }
        reportError(reason);
      } else if (discardRevision.current !== null) {
        setDiscardUncertain(true);
        setError(m.discardOutcomeUnknown);
      } else reportError(reason);
    } finally {
      terminal.current = null;
      setDiscarding(false);
    }
  }

  function minimize() {
    modeChanged('minimized');
    requestAnimationFrame(() => restore.current?.focus());
  }

  function resize() {
    modeChanged(mode === 'expanded' ? 'docked' : 'expanded');
  }

  function handleEscape(event: KeyboardEvent) {
    if (event.key !== 'Escape' || minimized || event.defaultPrevented || event.nativeEvent.isComposing) return;
    event.preventDefault();
    if (confirmingDiscard) cancelDiscard();
    else if (scheduleOpen) {
      if (!sending) closeSchedule(true);
    } else if (!discarding) minimize();
  }

  return createPortal(<section className={`draft-window ${mode}`} hidden={!visible} aria-labelledby={headingId}
    onKeyDown={handleEscape}>
  <form className="composer panel" onSubmit={submit} onFocusCapture={(event) => {
    if (event.target instanceof HTMLElement && event.target.closest('.compose-body') &&
        event.target.matches('input:not([type="file"]), .mail-select-trigger, textarea, [contenteditable="true"]')) lastBodyFocus.current = event.target;
  }} onDragOver={(event) => {
    if (event.dataTransfer.types.includes('Files')) event.preventDefault();
  }} onDrop={(event) => {
    if (event.defaultPrevented || !event.dataTransfer.files.length) return;
    event.preventDefault();
    if (!minimized) void uploadAction.current(Array.from(event.dataTransfer.files), 'attachment');
  }}>
    <header className="panel-heading compose-heading">
      {minimized ? <button type="button" className="compose-title-action quiet" ref={restore}
        aria-label={m.openNamedDraft({ subject: title })} aria-controls={bodyId} aria-expanded={false}
        title={m.openNamedDraft({ subject: title })} onClick={() => modeChanged(restoreMode)}>
        <span id={headingId}>{title}</span>
        <svg aria-hidden="true" focusable="false" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round">
          <path d="m7 14 5-5 5 5" />
        </svg>
      </button> :
        <h2 id={headingId} ref={heading} tabIndex={-1} className={inline || mobile ? 'mail-sr-only' : undefined}>{title}</h2>}
      {inline && <button type="button" className="quiet inline-reply-addresses"
        aria-expanded={showEnvelope} aria-controls={envelopeId} disabled={envelopeRequired}
        onClick={() => {
          if (envelopeOpen && !finishRecipientQueries()) return;
          setEnvelopeOpen(!envelopeOpen);
        }}>
        <strong>{m.to()}</strong>
        <span>{[...draft.to, ...draft.cc].join(', ')}</span>
        {draft.bcc.length > 0 && <span className="inline-bcc-count">{m.bcc()} {draft.bcc.length}</span>}
        <svg aria-hidden="true" focusable="false" width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5">
          <path d="m4 6 4 4 4-4" />
        </svg>
      </button>}
      <div className="compose-controls">
        {!inline && !minimized && <button type="button" className="quiet" aria-label={m.minimizeDraft()} title={m.minimizeDraft()}
          aria-controls={bodyId} aria-expanded={true} disabled={confirmingDiscard || discarding} onClick={minimize}>
          <svg aria-hidden="true" focusable="false" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round">
            <path d={mobile ? "M20 12H4m7-7-7 7 7 7" : "M6 17h12"} />
          </svg>
        </button>}
        {inline && <button type="button" className="quiet pop-out-reply" onClick={() => modeChanged('docked')}
          aria-label={m.popOutReply()} title={m.popOutReply()}>
          <svg aria-hidden="true" focusable="false" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round">
            <path d="M12 5H5v14h14v-7M12 12l8-8m-7 0h7v7" />
          </svg>
        </button>}
        {!inline && !minimized && !mobile && <button type="button" className="quiet" aria-label={resizeLabel} title={resizeLabel} onClick={resize}>
          <svg aria-hidden="true" focusable="false" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round">
            <path d={mode === 'expanded' ? 'M5 9h4V5m10 4h-4V5M5 15h4v4m10-4h-4v4' : 'M9 5H5v4m10-4h4v4M5 15v4h4m10-4v4h-4'} />
          </svg>
        </button>}
        {!inline && <button type="button" className="quiet" aria-label={minimized ? m.closeNamedDraft({ subject: title }) : m.close()}
          title={minimized ? m.closeNamedDraft({ subject: title }) : m.close()} disabled={fieldsDisabled || uploading}
          onClick={() => void saveAndClose()}>
          <svg aria-hidden="true" focusable="false" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round">
            <path d="m7 7 10 10M17 7 7 17" />
          </svg>
        </button>}
      </div>
    </header>
    <div className="compose-body" id={bodyId} hidden={minimized}>
    <fieldset className="compose-fields" disabled={fieldsDisabled}>
    <div className="compose-envelope">
    {!mailbox.sendAs.length
      ? <div className="sender-address"><strong>{m.from()}</strong> <span>{draft.from || m.noSendingAddresses()}</span>
        {draft.from && <small className="recipient-issue" role="status">{m.noSendingAddresses()}</small>}</div>
      : mailbox.sendAs.length === 1 && canSendFrom
      ? <div className="sender-address"><strong>{m.from()}</strong> <span>{draft.from}</span></div>
      : <label>{m.from()}<MailSelect label={m.from()} describedBy={!canSendFrom ? envelopeId + "-sender" : undefined}
        value={draft.from} onChange={(from) => update({ from })}
        options={[
          ...(!canSendFrom ? [{ value: draft.from, label: draft.from || m.from(), disabled: true }] : []),
          ...mailbox.sendAs.map((email) => ({ value: email, label: email })),
        ]} />{!canSendFrom && <small id={envelopeId + "-sender"} className="recipient-issue" role="status">{m.senderUnavailable()}</small>}</label>}
    </div>
    <div id={envelopeId} className="compose-envelope" hidden={!showEnvelope}>
    {recipientEditor('to', m.to(), !extraRecipients && (
      <button className="quiet compose-add-cc" type="button" onClick={() => {
        setExtraRecipients(true);
        requestAnimationFrame(() => recipientInputs.current.cc?.focus());
      }}>{m.addCc()}</button>
    ))}
    {extraRecipients && <>
      {recipientEditor('cc', m.cc())}
      {recipientEditor('bcc', m.bcc())}
    </>}
    <label>{m.subject()}<input value={draft.subject} onChange={(event) => update({ subject: event.target.value })} maxLength={400} /></label>
    </div>
    <div className="editor-shell">
      <RichTextEditor editor={editor} bodyClassName="editor-content" bodyId={htmlEditorId}
        toolbar={{ className: 'toolbar', ref: formatToolbar, id: formattingId, hidden: !formattingOpen && !editingHtml }}
        disabled={!editor || fieldsDisabled || uploading}
        onInsertImages={(files, position) => void uploadAction.current(files, 'inline', position)}
        onBodyDrop={(files, position) => void uploadAction.current(files, 'body-drop', position)}
        onBodyKeyDownCapture={handleEscape}
        afterImageTool={<button type="button" className="compose-html-toggle" aria-pressed={htmlSource !== null}
          aria-label={m.editMailHtml()} title={m.editMailHtml()} aria-controls={htmlEditorId}
          disabled={!editor || fieldsDisabled || uploading} onClick={toggleHtmlEditor}>HTML</button>}
        source={htmlSource !== null ? <div className="compose-html-source">
          <p id={`${htmlEditorId}-hint`}>{m.mailHtmlHint()}</p>
          <textarea id={htmlEditorId} ref={htmlInput} aria-label={m.mailHtmlSource()} aria-describedby={`${htmlEditorId}-hint`}
            spellCheck={false} autoCapitalize="off" readOnly={uploading} dir="ltr" value={htmlSource} onChange={(event) => {
              const source = event.target.value;
              setHtmlSource(source);
              setHtmlModeNotice(false);
              editHtmlSource(source);
            }} />
          {htmlModeNotice && <p role="status">{m.mailHtmlRichUnavailable()}</p>}
          {previewBody && <section className="compose-html-preview" aria-label={m.mailHtmlPreview()}>
            <p>{m.mailHtmlPreview()}</p>
            <MessageFrame html={previewBody.html} text={previewBody.text} images={imagePreviews} previewRemoteImages />
          </section>}
        </div> : undefined}>
        {!editingHtml && <>
          <button type="button" onClick={() => editor?.chain().focus().toggleBold().run()}><strong>{m.bold()}</strong></button>
          <button type="button" onClick={() => editor?.chain().focus().toggleItalic().run()}><em>{m.italic()}</em></button>
          <button type="button" onClick={() => editor?.chain().focus().toggleUnderline().run()}><u>{m.underline()}</u></button>
          <button type="button" onClick={() => editor?.chain().focus().toggleHeading({ level: 2 }).run()}>{m.heading()}</button>
          <button type="button" onClick={() => editor?.chain().focus().toggleBulletList().run()}>{m.bullets()}</button>
          <button type="button" onClick={() => editor?.chain().focus().toggleOrderedList().run()}>{m.numbering()}</button>
          <button type="button" onClick={() => editor?.chain().focus().toggleBlockquote().run()}>{m.quote()}</button>
          <button type="button" onClick={() => {
            const href = window.prompt(m.linkAddress());
            if (href && /^(https?:\/\/|mailto:)/i.test(href)) editor?.chain().focus().extendMarkRange('link').setLink({ href }).run();
          }}>{m.link()}</button>
        </>}
      </RichTextEditor>
    </div>
    {parts.quote && <details className="reply-quote" onToggle={(event) => {
      if (event.currentTarget.open) event.currentTarget.scrollIntoView({ block: 'start' });
    }}>
      <summary>{m.originalMessage()}</summary>
      <button type="button" className="quiet" disabled={!editor} onClick={() => {
        if (!editor) return;
        setParts({ body: parts.body, quote: null });
        if (htmlSource !== null) {
          editHtmlSource(htmlSource, latest.current.attachments, null);
          htmlInput.current?.focus();
        } else {
          editBody(editor.getHTML(), editor.getText(), latest.current.attachments, null);
          editor.commands.focus();
        }
      }}>{m.removeQuote()}</button>
      <MessageFrame html={parts.quote.html} text={parts.quote.text} />
    </details>}
    <input ref={fileInput} hidden type="file" multiple onChange={(event) => { void uploadAction.current(Array.from(event.currentTarget.files ?? []), 'attachment'); event.currentTarget.value = ''; }} />
    <div className="chips">{draft.attachments.map((file) => <span className="chip" key={file.id}><span>{file.name}</span><button type="button" aria-label={m.removeAttachment({ name: file.name })} disabled={sending || uploading || !editor} onClick={() => {
      const attachments = latest.current.attachments.filter((item) => item.id !== file.id);
      if (htmlSource !== null) setHtmlSource(editHtmlSource(htmlSource, attachments));
      else if (editor) editBody(editor.getHTML(), editor.getText(), attachments);
    }}>×</button></span>)}</div>
    </fieldset>
    {missingDraft && <div role="alert" className="notice">{m.missingDraft()}
      <button type="button" disabled={uploading || copying} onClick={() => {
        if (!finishRecipientQueries()) return;
        void saveCopy(latest.current).then(() => {
          if (isActive()) { recovery.clear(); close(); }
        }).catch((reason) => reportError(reason));
      }}>{m.saveNewDraft()}</button></div>}
    {conflict && !missingDraft && <div role="alert" className="notice">{m.draftConflict()}
      <div className="actions"><button type="button" disabled={uploading || copying} onClick={() => chooseVersion(true)}>{m.useMine()}</button><button type="button" disabled={uploading || copying} onClick={() => chooseVersion(false)}>{m.useServer()}</button></div></div>}
    {error && <p className="error" role="alert">{error}</p>}
    </div>
    {(scheduleOpen || scheduled) && <div ref={scheduleArea} className="compose-schedule-area" hidden={!scheduleOpen || minimized}>
      <ScheduleSendPanel id={scheduleId} open={scheduleOpen && !minimized && visible} selection={scheduled}
        disabled={fieldsDisabled} confirmDisabled={sendDisabled} needsRecipient={needsRecipient} configuredTimeZone={timeZone}
        expired={scheduleExpired} cancel={() => closeSchedule(true)} confirm={(date) => void send(date)} select={(value) => {
          setScheduled(value);
          setScheduleExpired(false);
        }} />
    </div>}
    <footer className="compose-footer" hidden={minimized}>
      <div className="compose-footer-row">
        <div className="actions compose-send-actions">
          <div className="compose-send-group">
            <button type={scheduled ? 'button' : 'submit'} className="primary compose-send" disabled={sendDisabled || scheduleOpen}
              aria-describedby={showScheduleSummary ? `${scheduleId}-summary` : undefined}
              aria-label={scheduled ? m.scheduleReview() : m.send()}
              onClick={scheduled ? () => setScheduleOpen(true) : undefined}>
              {mobile ? <MailIcon name={scheduled ? 'calendar' : 'send'} /> : scheduled ? m.scheduleReview() : m.send()}
            </button>
            <button ref={scheduleToggle} type="button" className="primary compose-schedule-toggle" aria-label={m.sendLater()} title={m.sendLater()}
              aria-expanded={scheduleOpen} aria-controls={scheduleOpen || scheduled ? scheduleId : undefined}
              disabled={fieldsDisabled} onClick={() => {
                if (scheduleOpen) closeSchedule(true);
                else setScheduleOpen(true);
              }}>
              <svg aria-hidden="true" focusable="false" width="12" height="12" viewBox="0 0 12 12" fill="currentColor">
                <path d="M2 4h8L6 8z" />
              </svg>
            </button>
          </div>
          {htmlSource === null && <button className="quiet compose-icon" type="button" aria-label={m.formatting()} title={m.formatting()}
            aria-expanded={formattingOpen} aria-controls={formattingId} disabled={fieldsDisabled} onClick={(event) => {
              setFormattingOpen(!formattingOpen);
              if (!formattingOpen && event.detail === 0) requestAnimationFrame(() => formatToolbar.current?.querySelector('button')?.focus());
            }}><span aria-hidden="true" className="compose-format-icon">Aa</span></button>}
          <button className={uploading ? 'quiet' : 'quiet compose-icon'} type="button" aria-label={uploading ? m.uploading() : m.attachFiles()} title={m.attachFiles()}
            disabled={uploading || fieldsDisabled} onClick={() => fileInput.current?.click()}>
            {uploading ? m.uploading() : (
              <svg aria-hidden="true" focusable="false" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round">
                <path d="m9 13 5-5a2 2 0 0 1 3 3l-6 6a4 4 0 0 1-6-6l7-7a5 5 0 0 1 7 7l-7 7" />
              </svg>
            )}
          </button>
        </div>
        <button ref={discardButton} className={discardUncertain ? 'quiet discard-retry' : 'quiet compose-icon'} type="button"
          aria-label={discardLabel} title={discardLabel} disabled={uploading || sending || closing || discarding || confirmingDiscard || Boolean(conflict) || missingDraft}
          onClick={() => {
            if (scheduleOpen) closeSchedule(false);
            if (discardUncertain || isEmptyNewDraft()) void discard();
            else {
              discardConfirmationOpen.current = true;
              setConfirmingDiscard(true);
            }
          }}>
          {discardUncertain ? discardLabel : (
            <svg aria-hidden="true" focusable="false" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round">
              <path d="M4 7h16M9 7V4h6v3m3 0-1 13H7L6 7m4 4v5m4-5v5" />
            </svg>
          )}
        </button>
      </div>
      {confirmingDiscard && <div className="discard-confirmation" role="group"
        aria-label={m.confirmDiscardDraft({ subject: title })} aria-describedby={`${headingId}-discard-note`}>
        <div className="discard-copy">
          <strong>{m.discardDraftQuestion()}</strong>
          <p id={`${headingId}-discard-note`}>{attemptedSave.current ? m.discardToTrash() : m.discardLocalDraft()}</p>
        </div>
        <div className="actions">
          <button type="button" className="quiet" onClick={() => void discard()}>{m.discardDraft()}</button>
          <button type="button" className="primary" ref={cancelDiscardButton} onClick={cancelDiscard}>{m.cancel()}</button>
        </div>
      </div>}
      <div className="compose-footer-meta">
        {showScheduleSummary && <p className="compose-schedule-summary" id={`${scheduleId}-summary`} role="status">
          <time dateTime={scheduled.toISOString()}>{new Intl.DateTimeFormat(getLocale(), {
            timeZone: resolveScheduleTimeZone(timeZone), dateStyle: 'medium', timeStyle: 'short',
          }).format(scheduled)}</time>
        </p>}
        <output aria-live="polite">{status}</output>
      </div>
    </footer>
  </form>
  </section>, host);
}
