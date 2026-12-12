import assert from 'node:assert/strict';
import test from 'node:test';
import { JSDOM } from 'jsdom';
import { OptionBuilderHelper } from '../../src/components/forms/fields/option_builder_helper.js';
import { NotAvailableWidget } from '../../src/components/forms/widgets/not_available_widget.js';
import { renderRichHtml } from '../../src/utils/html.js';

test('a gallery opens at the chosen photo and navigates after sanitization', () => {
    const dom = new JSDOM('<main></main>');
    // jsdom provides the element but delegates opening and closing to browsers.
    const dialogPrototype = dom.window.HTMLDialogElement.prototype;
    dialogPrototype.showModal = function () { this.open = true; };
    dialogPrototype.close = function () {
        this.open = false;
        this.dispatchEvent(new dom.window.Event('close'));
    };
    const previousDocument = globalThis.document;
    globalThis.document = dom.window.document;
    try {
        const main = document.querySelector('main');
        const description = '<p><img src="inline.png"></p>' +
            '<figure class="html-image-gallery">' +
            '<img src="first.png" alt="First" onerror="bad()">' +
            '<img src="second.png" alt="Second"></figure>';
        const choice = OptionBuilderHelper.buildOptionWrapper(
            {id: 'products', type: 'product_type', data: {}},
            {title: 'Product', description}, {}, 'radio', true,
        );
        main.append(choice);
        assert.equal(renderRichHtml(description).toString().includes('html-gallery-thumbnail'), true);
        assert.equal(main.querySelector('p button'), null);
        const thumbnails = main.querySelectorAll('figure button');
        assert.equal(thumbnails.length, 2);
        assert.equal(thumbnails[0].querySelector('img').hasAttribute('onerror'), false);

        thumbnails[1].click();
        assert.equal(choice.querySelector('input').checked, false);
        const dialog = document.querySelector('dialog[open]');
        assert.equal(dialog.querySelector('img').alt, 'Second');
        dialog.dispatchEvent(new dom.window.KeyboardEvent('keydown', {key: 'ArrowLeft', bubbles: true}));
        assert.equal(dialog.querySelector('img').alt, 'First');
        dialog.querySelector('.html-gallery-close').click();
        assert.equal(document.querySelector('dialog'), null);
        assert.equal(document.activeElement, thumbnails[1]);
    } finally {
        globalThis.document = previousDocument;
        dom.window.close();
    }
});

test('a closed form renders its gallery without exposing checkout controls', () => {
    const dom = new JSDOM('<main></main>');
    const previousDocument = globalThis.document;
    globalThis.document = dom.window.document;
    try {
        const container = document.querySelector('main');
        NotAvailableWidget.render(container, {
            headerOff: '<figure class="html-image-gallery"><img src="closed.png" alt="Photo" onerror="bad()"></figure>',
        });
        const gallery = container.querySelector('.not-available-message .html-gallery-thumbnail');
        assert.equal(gallery.getAttribute('aria-label'), 'Photo');
        assert.equal(gallery.querySelector('img').hasAttribute('onerror'), false);
        assert.equal(container.querySelector('form, input, button[type=submit]'), null);
    } finally {
        globalThis.document = previousDocument;
        dom.window.close();
    }
});
