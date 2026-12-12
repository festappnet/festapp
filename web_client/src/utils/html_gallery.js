import { LocalizationService } from '../services/localization_service.js';

const gallerySelector = 'figure.html-image-gallery';
const thumbnailSelector = 'button.html-gallery-thumbnail';
const installedDocuments = new WeakSet();
const text = (key, params) => LocalizationService.tr(key, params);

function control(document, label, symbol) {
    const button = document.createElement('button');
    button.type = 'button';
    button.setAttribute('aria-label', label);
    button.textContent = symbol;
    return button;
}

function openGallery(trigger) {
    const document = trigger.ownerDocument;
    const gallery = trigger.closest(gallerySelector);
    const buttons = Array.from(gallery.querySelectorAll(':scope > button.html-gallery-thumbnail'));
    const images = buttons.map(button => button.firstElementChild);
    const dialog = document.createElement('dialog');
    dialog.className = 'html-gallery-viewer';
    dialog.setAttribute('aria-label', text('HtmlEditor.gallery'));
    const close = control(document, text('Common.close'), '×');
    close.className = 'html-gallery-close';
    close.autofocus = true;
    const picture = document.createElement('img');
    const status = document.createElement('span');
    status.setAttribute('aria-live', 'polite');
    const previous = control(document, text('HtmlEditor.previousImage'), '‹');
    const next = control(document, text('HtmlEditor.nextImage'), '›');
    const navigation = document.createElement('div');
    navigation.className = 'html-gallery-navigation';
    navigation.append(previous, status, next);
    dialog.append(close, picture, navigation);
    document.body.append(dialog);

    let index = buttons.indexOf(trigger);
    const show = (nextIndex) => {
        if (nextIndex < 0 || nextIndex >= images.length) return;
        index = nextIndex;
        const source = images[index].getAttribute('src');
        picture.alt = images[index].alt;
        picture.src = source;
        status.textContent = text('HtmlEditor.galleryImage', {current: index + 1, total: images.length});
        previous.disabled = index === 0;
        next.disabled = index === images.length - 1;
    };

    let touchStart;
    dialog.addEventListener('touchstart', event => {
        touchStart = event.touches.length === 1 ? event.touches[0].clientX : undefined;
    }, {passive: true});
    dialog.addEventListener('touchend', event => {
        if (touchStart === undefined) return;
        const distance = event.changedTouches[0].clientX - touchStart;
        touchStart = undefined;
        if (Math.abs(distance) > 40) show(index + (distance < 0 ? 1 : -1));
    }, {passive: true});
    dialog.addEventListener('touchcancel', () => { touchStart = undefined; });
    dialog.addEventListener('keydown', event => {
        if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return;
        event.preventDefault();
        event.stopPropagation();
        show(index + (event.key === 'ArrowLeft' ? -1 : 1));
    });
    close.addEventListener('click', () => dialog.close());
    previous.addEventListener('click', () => show(index - 1));
    next.addEventListener('click', () => show(index + 1));
    dialog.addEventListener('close', () => {
        dialog.remove();
        trigger.focus({preventScroll: true});
    }, {once: true});
    show(index);
    dialog.showModal();
}

/** Add controls after sanitization. The saved markup continues to use plain images. */
export function addHtmlGalleryControls(sanitized, document) {
    if (!sanitized.includes('html-image-gallery') || !document?.createElement) return sanitized;
    const template = document.createElement('template');
    template.innerHTML = sanitized;
    for (const gallery of template.content.querySelectorAll(gallerySelector)) {
        const images = Array.from(gallery.querySelectorAll(':scope > img[src]'))
            .filter(image => image.getAttribute('src'));
        images.forEach((image, index) => {
            const button = document.createElement('button');
            button.type = 'button';
            button.className = 'html-gallery-thumbnail';
            button.setAttribute('aria-haspopup', 'dialog');
            button.setAttribute('aria-label', image.alt || text('HtmlEditor.galleryImage', {
                current: index + 1, total: images.length,
            }));
            image.loading = 'lazy';
            image.replaceWith(button);
            button.append(image);
        });
    }
    if (!installedDocuments.has(document)) {
        installedDocuments.add(document);
        document.addEventListener('click', event => {
            const trigger = event.target.closest?.(thumbnailSelector);
            if (trigger?.parentElement?.matches(gallerySelector)) openGallery(trigger);
        });
    }
    return template.innerHTML;
}
