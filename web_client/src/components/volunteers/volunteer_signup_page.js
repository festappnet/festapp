import { AppConfig } from '../../app_config.js';
import { LocalizationService } from '../../services/localization_service.js';
import { SupabaseService } from '../../services/supabase_service.js';
import { randomUuid } from '../../utils/random_uuid.js';
import './volunteer_signup_page.css';

const label = key => LocalizationService.tr('VolunteerSignup.' + key);

function element(tag, value, className) {
    const node = document.createElement(tag);
    if (value !== undefined) node.textContent = value;
    if (className) node.className = className;
    return node;
}

function button(text, action) {
    const node = element('button', text);
    node.type = 'button';
    node.addEventListener('click', action);
    return node;
}

export async function mountVolunteerSignup(host, link) {
    const preview = new URLSearchParams(location.search).get('preview') === '1';
    const invite = window.__festappVolunteerSignupInvite;
    const token = !preview && invite?.link === link ? invite.token : null;
    const personal = token !== null;
    const client = personal ? SupabaseService.getGuestClient() : SupabaseService.getClient();
    const scope = { p_organization: AppConfig.organization, p_link: link };
    const credentials = personal ? { p_token: token } : {};
    const surface = element('main', undefined, 'volunteer-signup');
    const announcement = element('p');
    announcement.setAttribute('role', 'status');
    host.replaceChildren(surface, announcement);
    host.style.display = 'block';
    let page;
    let actor;
    let pending;
    let busy = false;
    let mineOnly = false;
    let availableOnly = false;
    let day = '';
    let type = '';
    let disposed = false;
    let generation = 0;
    let storageKey;
    let reloadTimer;

    async function reload() {
        const requested = ++generation;
        const accountSession = personal ? null : (await client.auth.getSession()).data.session;
        const { data, error } = await client.rpc(
            personal ? 'get_volunteer_signup_by_link' : 'get_public_volunteer_signup',
            personal ? { ...scope, ...credentials } : { ...scope, p_preview: preview },
        );
        if (disposed || requested !== generation) return;
        const account = personal ? data?.linkId : accountSession?.user.id;
        if (account !== actor || !storageKey) {
            actor = account;
            storageKey = 'volunteer-signup:' + JSON.stringify([scope, actor]);
            pending = null;
            if (actor) {
                try { pending = JSON.parse(sessionStorage.getItem(storageKey)); }
                catch { /* The active in-memory request remains valid. */ }
            }
        }
        page = data;
        render(Boolean(error));
    }

    async function change(shift) {
        if (!actor || busy || preview) return;
        if (!pending) {
            pending = { ...scope, p_shift: shift.id, p_command_id: randomUuid(), p_join: !shift.mine };
            try { sessionStorage.setItem(storageKey, JSON.stringify(pending)); }
            catch { /* In-memory retry still retains the exact request. */ }
        }
        const request = pending;
        const requestStorageKey = storageKey;
        busy = true;
        render();
        let message = 'retry';
        try {
            const { data, error } = await client.rpc(
                personal ? 'change_volunteer_signup_by_link' : 'change_volunteer_signup',
                { ...request, ...credentials },
            );
            if ((!error && ['applied', 'unchanged', 'conflict'].includes(data?.status)) || error?.code === '42501') {
                try { sessionStorage.removeItem(requestStorageKey); } catch { /* Storage is optional. */ }
                if (pending === request) pending = null;
                message = error ? 'ineligible' : data.data?.reason || (request.p_join ? 'joined' : 'cancelled');
            }
        } catch { /* Keep the same request for the next attempt. */ }
        busy = false;
        if (disposed) return;
        await reload();
        announcement.textContent = label(message);
    }

    function openAccountLogin() {
        if (!document.querySelector('login-modal')) document.body.appendChild(document.createElement('login-modal'));
    }

    function render(failed = false) {
        if (disposed) return;
        const focused = surface.contains(document.activeElement) ? document.activeElement?.dataset.focus : null;
        surface.replaceChildren(element('h1', page?.title || label('publicTitle')));
        if (failed || !page) {
            surface.append(element('p', label(failed ? 'loadFailed' : personal ? 'personalLinkInvalid' : 'closed')));
            if (failed) surface.append(button(label('retry'), () => void reload()));
            return;
        }
        if (page.personalLinkRequired) {
            surface.append(element('p', label('personalLinkRequired')));
            if (!actor) surface.append(button(label('login'), openAccountLogin));
            return;
        }
        const shifts = page.shifts || [];
        const owned = shifts.filter(shift => shift.mine);
        const points = owned.reduce((sum, shift) => sum + shift.points, 0);
        const header = element('section', undefined, 'volunteer-signup-summary');
        header.append(element('strong', page.target
            ? LocalizationService.tr('VolunteerSignup.progress', { points, target: page.target })
            : LocalizationService.tr('VolunteerSignup.points', { count: points })));
        if (page.target) {
            const progress = element('progress');
            progress.max = page.target;
            progress.value = points;
            progress.setAttribute('aria-label', label('goal'));
            header.append(progress, element('span', label(points >= page.target ? 'goalMet' : 'belowGoal')));
        }
        const mine = button(label('mine'), () => { mineOnly = !mineOnly; render(); });
        mine.setAttribute('aria-pressed', String(mineOnly));
        mine.dataset.focus = 'mine';
        header.append(mine);
        if (preview) header.append(element('p', label('preview')));
        if (!preview && !actor && page.open) {
            header.append(button(label('login'), openAccountLogin));
        } else if (!preview && actor && !page.eligible) {
            header.append(element('p', label('ineligible')));
        }
        if (!page.open) header.append(element('p', label('closed')));
        if (!preview && pending) {
            const retry = button(label('retry'), () => void change());
            retry.disabled = busy;
            retry.dataset.focus = 'retry';
            header.append(retry);
        }
        surface.append(header);

        const locale = LocalizationService.currentLocale;
        const dateFormat = new Intl.DateTimeFormat(locale, { dateStyle: 'medium', timeStyle: 'short', timeZone: page.timezone });
        const dayFormat = new Intl.DateTimeFormat(locale, { weekday: 'long', month: 'long', day: 'numeric', timeZone: page.timezone });
        const filters = element('section', undefined, 'volunteer-signup-filters');
        const days = [...new Set(shifts.map(shift => dayFormat.format(new Date(shift.start))))];
        const types = [...new Set(shifts.map(shift => shift.type).filter(Boolean))].sort((a, b) => a.localeCompare(b, locale));
        const appendFilter = (key, values, active, onChange) => {
            const field = element('label', label(key));
            const input = element('select');
            input.dataset.focus = key;
            for (const value of ['', ...values]) {
                const option = element('option', value || label('all'));
                option.value = value;
                input.append(option);
            }
            input.value = active;
            input.addEventListener('change', () => { onChange(input.value); render(); });
            field.append(input);
            filters.append(field);
        };
        appendFilter('day', days, day, value => { day = value; });
        appendFilter('type', types, type, value => { type = value; });
        const available = button(label('availableOnly'), () => { availableOnly = !availableOnly; render(); });
        available.setAttribute('aria-pressed', String(availableOnly));
        available.dataset.focus = 'available';
        filters.append(available);
        surface.append(filters);

        const visible = shifts.filter(shift => (!mineOnly || shift.mine)
            && (!day || dayFormat.format(new Date(shift.start)) === day)
            && (!type || type === shift.type)
            && (!availableOnly || shift.mine || shift.available > 0));
        const list = element('section', undefined, 'volunteer-signup-list');
        let previousDay;
        for (const shift of visible) {
            const heading = dayFormat.format(new Date(shift.start));
            if (heading !== previousDay) {
                list.append(element('h2', heading));
                previousDay = heading;
            }
            const card = element('article');
            card.append(element('h3', shift.title), element('p', [
                dateFormat.format(new Date(shift.start)) + ' – ' + dateFormat.format(new Date(shift.end)),
                shift.place, shift.type,
            ].filter(Boolean).join(' · ')));
            if (shift.description) card.append(element('p', shift.description, 'volunteer-signup-description'));
            card.append(element('p', [
                label(shift.difficulty),
                LocalizationService.tr('VolunteerSignup.points', { count: shift.points }),
                shift.mine ? label('joined') : shift.available
                    ? LocalizationService.tr('VolunteerSignup.free', { count: shift.available })
                    : label('full'),
            ].join(' · '), 'volunteer-signup-detail'));
            if (!preview && page.eligible) {
                const action = button(label(shift.mine ? 'cancel' : 'join'), () => void change(shift));
                action.disabled = !!pending || busy || shift.started || (!shift.mine && (!page.open || shift.available < 1));
                action.dataset.focus = shift.id;
                card.append(action);
            }
            list.append(card);
        }
        if (!visible.length) list.append(element('p', label('noOffers')));
        surface.append(list);
        if (focused) [...surface.querySelectorAll('[data-focus]')]
            .find(node => node.dataset.focus === focused)?.focus();
    }

    const subscription = personal ? null : client.auth.onAuthStateChange((_, session) => {
        if (actor !== session?.user?.id) {
            generation++;
            page = null;
            render();
        }
        clearTimeout(reloadTimer);
        reloadTimer = setTimeout(() => { if (!disposed) void reload(); }, 0);
    }).data.subscription;
    await reload();
    return () => {
        disposed = true;
        clearTimeout(reloadTimer);
        subscription?.unsubscribe();
        surface.remove();
        announcement.remove();
    };
}
