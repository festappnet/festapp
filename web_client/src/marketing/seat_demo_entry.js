export function initSeatDemo(copy = {}) {
    const demo = document.querySelector('[data-seat-demo]');
    if (!demo) return;
    const launch = demo.querySelector('[data-seat-start]');
    const status = demo.querySelector('[data-seat-load-status]');
    launch.hidden = false;
    launch.onclick = async () => {
        launch.disabled = true;
        launch.setAttribute('aria-busy', 'true');
        status.removeAttribute('data-seat-load-error');
        status.textContent = copy.loading ?? 'Načítáme plánek…';
        try {
            const { mountSeatDemo } = await import('./seat_demo.js');
            await mountSeatDemo(demo, copy);
            demo.querySelector('[data-seat-poster]')?.setAttribute('hidden', '');
            demo.querySelector('[data-seat-controls]').hidden = false;
            demo.querySelector('[data-seat-summary]').hidden = false;
            launch.hidden = true;
            status.textContent = copy.ready ?? 'Plánek je připravený.';
            demo.querySelector('[data-seat-zoom-in]').focus({ preventScroll: true });
        } catch (error) {
            demo.querySelector('[data-seat-map]').hidden = true;
            status.setAttribute('data-seat-load-error', '');
            status.textContent = copy.error ?? 'Plánek se nepodařilo načíst. Zkuste to znovu nebo si přehrajte ukázku níže.';
            console.error('Unable to mount seat demo', error);
        } finally {
            launch.removeAttribute('aria-busy');
            launch.disabled = false;
            if (status.hasAttribute('data-seat-load-error') && document.activeElement === document.body) {
                launch.focus({ preventScroll: true });
            }
        }
    };
}
