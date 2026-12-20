import kernelUrl from '@festapp/venue-layout/kernel?url';
import { loadKernel, mount } from '@festapp/venue-layout';
import { FeatureBlueprint as EnglishBlueprint, Common as EnglishCommon } from '../../../assets/translations/en.json';
import { FeatureBlueprint, Common } from '../../../assets/translations/cs.json';
import { FeatureBlueprint as SlovakBlueprint, Common as SlovakCommon } from '../../../assets/translations/sk.json';
import { BlueprintLayoutAdapter } from '../components/blueprint/blueprint_layout_adapter.js';
import { SeatStates } from '../components/blueprint/blueprint_config.js';
import { formatPrice } from '../utils/formatters.js';
import { layout as czechLayout, layoutResources as baseResources } from './seat_demo_layout.json';

import englishLayout from './seat_demo_layout.en.json';

const localizedDemo = {
    en: { labels: englishLayout.labels, catalog: EnglishBlueprint.viewer, priceLabel: EnglishCommon.price, price: 25, currency: 'USD' },
    sk: {
        labels: { 'Sál': 'Sála', 'Taneční parket': 'Tanečný parket', 'sloup': 'stĺp' },
        catalog: SlovakBlueprint.viewer, priceLabel: SlovakCommon.price, price: 26, currency: 'EUR',
    },
    cs: { catalog: FeatureBlueprint.viewer, priceLabel: Common.price, price: 650, currency: 'CZK' },
};

const englishSeatFills = { available: '#2F8C73FF', occupied: '#A4B3C6FF' };
const englishHallShapeFills = {
    '#FFFFFFFF': '#203147FF',
    '#E6E6E6FF': '#334B65FF',
    '#8DA5FFFF': '#59749AFF',
};

function styleEnglishHall(layout) {
    const { kinds } = layout.styles;
    const labelColor = '#ECF3FBFF';
    const outline = '#8198B1FF';
    return {
        ...layout,
        canvas: { ...layout.canvas, fill: '#172538FF' },
        styles: {
            ...layout.styles,
            kinds: {
                ...kinds,
                seat: { ...kinds.seat, fill: englishSeatFills.available },
                table: {
                    ...kinds.table,
                    fill: '#334B65FF',
                    stroke: outline,
                    label: { ...kinds.table.label, color: labelColor },
                },
                text: { ...kinds.text, label: { ...kinds.text.label, color: labelColor } },
            },
        },
        nodes: layout.nodes.map(node => {
            if (node.kind === 'shape') {
                const { fill } = node.style;
                return { ...node, style: { ...node.style, fill: englishHallShapeFills[fill] ?? fill, stroke: outline } };
            }
            if (node.kind === 'text') {
                return { ...node, style: { ...node.style, label: { ...node.style.label, color: labelColor } } };
            }
            return node;
        }),
    };
}

function demoSeatPresentation(seats, locale) {
    if (locale !== 'en') return seats;
    return Object.fromEntries(Object.entries(seats).map(([id, seat]) => [
        id, seat.status === 'occupied' ? { ...seat, fill: englishSeatFills.occupied } : seat,
    ]));
}

const sampleOccupiedSeats = new Set(['1A', '1B', '3C', '4A', '4D', '6A', '6B', '6C', '8B', '8C', '10E', '12F', '20A', '20B']);

export async function mountSeatDemo(demo, copy = {}) {
    const language = demo.ownerDocument.documentElement.lang;
    const locale = Object.hasOwn(localizedDemo, language) ? language : 'cs';
    const { labels, catalog, priceLabel, price, currency } = localizedDemo[locale];
    const sampleTicket = { id: 1, title: copy.ticket ?? 'Vstupenka', price, currency_code: currency };
    const localizedLayout = labels ? {
        ...czechLayout,
        sections: czechLayout.sections.map(section => ({ ...section, title: labels[section.title] ?? section.title })),
        nodes: czechLayout.nodes.map(node => ({
            ...node,
            ...(labels[node.label] ? { label: labels[node.label] } : {}),
            ...(labels[node.text] ? { text: labels[node.text] } : {}),
        })),
    } : czechLayout;
    const layout = locale === 'en' ? styleEnglishHall(localizedLayout) : localizedLayout;
    // The viewer expects prepared glyph paths for authored decoration text.
    const layoutResources = locale === 'en'
        ? { ...baseResources, textLayouts: { ...baseResources.textLayouts, ...englishLayout.textLayouts } }
        : baseResources;
    await loadKernel(kernelUrl);

    // Authored scout-ball-182 template. Seat availability and prices are illustrative.
    const authoredScene = JSON.parse(globalThis.VenueLayoutKernel.compileScene(
        JSON.stringify(layout), JSON.stringify(layoutResources), '{}',
    ));
    const seatFills = Object.fromEntries(authoredScene.items.filter(item => item.kind === 'seat').map(item => [item.id, item.fill]));
    const seats = layout.nodes.filter(node => node.kind === 'seat');
    const spots = seats.map(node => ({
        id: node.id,
        state: sampleOccupiedSeats.has(node.label) ? SeatStates.ORDERED : SeatStates.AVAILABLE,
    }));
    const adapter = new BlueprintLayoutAdapter({
        layout, layoutResources, spots, products: [sampleTicket],
        seatBindings: seats.map(node => ({
            nodeId: node.id, spotId: node.id, title: node.label, productId: sampleTicket.id,
        })),
    }, {
        // The shared picker uses the same selection adapter as checkout. This
        // session updates only its in-memory selection, with no API credentials.
        session: { state: { tickets: [] }, async toggleSpotUnit() {} },
        seatFills, locale, priceLabel,
    });

    const map = demo.querySelector('[data-seat-map]');
    const zoomIn = demo.querySelector('[data-seat-zoom-in]');
    const zoomOut = demo.querySelector('[data-seat-zoom-out]');
    const clear = demo.querySelector('[data-seat-clear]');
    const seatLabels = demo.querySelector('[data-seat-labels]');
    const total = demo.querySelector('[data-seat-total]');
    map.hidden = false;

    if (locale === 'en') {
        demo.style.setProperty('--seat-demo-available', englishSeatFills.available);
        demo.style.setProperty('--seat-demo-occupied', englishSeatFills.occupied);
    }
    const options = adapter.options();
    const viewer = mount(map, {
        ...options,
        seatPresentation: demoSeatPresentation(options.seatPresentation, locale),
        messages: { ...FeatureBlueprint.viewer, ...catalog },
        minZoom: 1,
        maxZoom: 5,
        canvasCornerRadius: 12,
        onCameraChanged({ canZoomIn, canZoomOut }) {
            zoomIn.disabled = !canZoomIn;
            zoomOut.disabled = !canZoomOut;
        },
    });
    // At the stacked layout breakpoint, start close enough to tap seats.
    // The full hall remains available through the fit control.
    if (locale === 'en' && window.matchMedia('(max-width: 760px)').matches) {
        viewer.zoomBy(1.6);
    }
    // Keep ordinary scrolling available over the inline map. Pinch gestures
    // and the zoom buttons still use the shared viewer.
    map.addEventListener('wheel', event => {
        if (!event.ctrlKey) event.stopImmediatePropagation();
    }, { capture: true, passive: true });
    adapter.onPresentationChanged = seatPresentation => {
        viewer.update({ seatPresentation: demoSeatPresentation(seatPresentation, locale) });
        const selected = adapter.selectedSeats;
        const labels = selected.map(seat => seat.title).sort((a, b) => a.localeCompare(b, locale, { numeric: true }));
        seatLabels.textContent = labels.length ? labels.join(', ') : (copy.none ?? 'Zatím žádná');
        total.textContent = formatPrice(sampleTicket.price * selected.length, sampleTicket.currency_code, 0, locale);
        clear.disabled = !selected.length;
    };
    zoomIn.onclick = () => viewer.zoomBy(1.25);
    zoomOut.onclick = () => viewer.zoomBy(1 / 1.25);
    demo.querySelector('[data-seat-fit]').onclick = () => viewer.fitToScreen();
    clear.onclick = () => {
        adapter.updatePresentation(spots);
        zoomIn.focus({ preventScroll: true });
    };
}
