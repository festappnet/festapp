import { EditorContent, type Editor } from '@tiptap/react';
import { useId, useRef, useState, type ComponentPropsWithRef, type DragEvent, type KeyboardEventHandler, type ReactNode } from 'react';
import { m } from './paraglide/messages.js';
import './RichTextEditor.css';

type InsertFiles = (files: File[], position?: number) => void;

type Props = {
  editor: Editor | null;
  toolbar: Pick<ComponentPropsWithRef<'div'>, 'className' | 'hidden' | 'id' | 'ref'>;
  children: ReactNode;
  afterImageTool?: ReactNode;
  beforeBody?: ReactNode;
  source?: ReactNode;
  bodyClassName: string;
  bodyId?: string;
  onBodyKeyDownCapture?: KeyboardEventHandler<HTMLDivElement>;
  disabled: boolean;
  imageLimitReached?: boolean;
  onInsertImages: InsertFiles;
  onBodyDrop?: InsertFiles;
};

export function RichTextEditor({
  editor, toolbar, children, afterImageTool, beforeBody, source, bodyClassName, bodyId, onBodyKeyDownCapture,
  disabled, imageLimitReached, onInsertImages, onBodyDrop = onInsertImages,
}: Props) {
  const [imagesOpen, setImagesOpen] = useState(false);
  const [dragTarget, setDragTarget] = useState<'picker' | 'body' | null>(null);
  const pickerId = useId();
  const picker = useRef<HTMLInputElement>(null);
  const imageTool = useRef<HTMLButtonElement>(null);
  const pickerDisabled = disabled || imageLimitReached;

  function dragOver(event: DragEvent<HTMLDivElement>, target: 'picker' | 'body') {
    if (!event.dataTransfer.types.includes('Files') || editor?.view.dragging) return;
    event.preventDefault();
    event.stopPropagation();
    const blocked = target === 'picker' ? pickerDisabled : disabled;
    event.dataTransfer.dropEffect = blocked ? 'none' : 'copy';
    setDragTarget(blocked ? null : target);
  }

  function dragLeave(event: DragEvent<HTMLDivElement>, target: 'picker' | 'body') {
    if (event.relatedTarget instanceof Node && event.currentTarget.contains(event.relatedTarget)) return;
    setDragTarget(current => current === target ? null : current);
  }

  function insertImages(files: File[]) {
    if (pickerDisabled || !files.length) return;
    setImagesOpen(false);
    onInsertImages(files);
  }

  function dropFiles(event: DragEvent<HTMLDivElement>, target: 'picker' | 'body') {
    setDragTarget(null);
    const files = Array.from(event.dataTransfer.files);
    if (!files.length || editor?.view.dragging) return;
    event.preventDefault();
    event.stopPropagation();
    if (target === 'picker') {
      insertImages(files);
    } else if (editor && !disabled) {
      const position = editor.view.posAtCoords({ left: event.clientX, top: event.clientY })?.pos;
      onBodyDrop(files, position);
    }
  }

  return <>
    <div {...toolbar} role="group" aria-label={m.formatting()}>
      {children}
      <button type="button" ref={imageTool} disabled={pickerDisabled} aria-expanded={imagesOpen && !toolbar.hidden}
        aria-controls={pickerId} onMouseDown={event => event.preventDefault()}
        onClick={() => setImagesOpen(open => !open)}>{m.addInlineImage()}</button>
      {afterImageTool}
    </div>
    <div id={pickerId} hidden={!imagesOpen || toolbar.hidden}>
      <div className="rich-text-image-drop" data-drag-active={dragTarget === 'picker'}
        onDragOver={event => dragOver(event, 'picker')} onDragLeave={event => dragLeave(event, 'picker')}
        onDrop={event => dropFiles(event, 'picker')} onKeyDown={event => {
          if (event.key !== 'Escape') return;
          event.stopPropagation();
          setImagesOpen(false);
          imageTool.current?.focus();
        }}>
        <span>{m.dropInlineImages()}</span>
        <button type="button" disabled={pickerDisabled} onClick={() => picker.current?.click()}>{m.chooseInlineImages()}</button>
      </div>
    </div>
    <input hidden ref={picker} type="file" accept="image/png,image/jpeg,image/gif,image/webp" multiple
      disabled={pickerDisabled} onChange={event => {
        const files = Array.from(event.currentTarget.files ?? []);
        event.currentTarget.value = '';
        insertImages(files);
      }} />
    {beforeBody}
    {source ?? <EditorContent editor={editor} id={bodyId} className={bodyClassName} data-file-drag-active={dragTarget === 'body'}
      onKeyDownCapture={onBodyKeyDownCapture} onDragOver={event => dragOver(event, 'body')}
      onDragLeave={event => dragLeave(event, 'body')} onDropCapture={event => dropFiles(event, 'body')} />}
  </>;
}
