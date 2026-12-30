import { DOMSerializer } from '@tiptap/pm/model';
import { TextSelection } from '@tiptap/pm/state';
import type { EditorView } from '@tiptap/pm/view';
import { needsHtmlSource, signatureMarkup } from './markup';

// Intercept before ProseMirror parses clipboard HTML into its narrower schema.
// A temporary block node lets ProseMirror split paragraphs and replace selected
// text without modifying the live editor or losing marks around the insertion.
export function richPaste(view: EditorView, event: ClipboardEvent) {
  const html = event.clipboardData?.getData('text/html');
  if (!html || !view.editable) return null;
  const safe = signatureMarkup(html);
  if (!needsHtmlSource(safe)) return null;

  const { state } = view;
  const doc = document.implementation.createHTMLDocument('');
  const pasted = doc.createElement('template');
  pasted.innerHTML = safe;
  const block = pasted.content.querySelector('table, p, div, blockquote, ol, ul, pre, h1, h2, h3, h4, hr, img');
  const marker = crypto.randomUUID();
  const transaction = state.tr;
  const selection = view.dom.ownerDocument.getSelection();
  // Paste can arrive before ProseMirror has observed the latest caret move.
  if (state.selection instanceof TextSelection && view.hasFocus() && selection?.anchorNode && selection.focusNode &&
    view.dom.contains(selection.anchorNode) && view.dom.contains(selection.focusNode)) {
    const anchor = state.doc.resolve(view.posAtDOM(selection.anchorNode, selection.anchorOffset));
    const head = state.doc.resolve(view.posAtDOM(selection.focusNode, selection.focusOffset));
    transaction.setSelection(TextSelection.between(anchor, head));
  }
  if (block) transaction.replaceSelectionWith(state.schema.nodes.image.create({ src: marker }));
  else transaction.insertText(marker);
  const root = doc.createElement('div');
  root.append(DOMSerializer.fromSchema(state.schema).serializeFragment(transaction.doc.content, { document: doc }));
  if (block) root.querySelector(`img[src="${marker}"]`)?.replaceWith(marker);
  const serialized = root.innerHTML;
  if (!serialized.includes(marker)) return null;
  event.preventDefault();
  return serialized.replace(marker, () => safe);
}
