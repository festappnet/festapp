import { AppConfig } from '../../app_config.js';
import { LocalizationService } from '../../services/localization_service.js';
import { SupabaseService } from '../../services/supabase_service.js';
import { formatDisplayNumber } from '../../utils/formatters.js';
import { randomUuid } from '../../utils/random_uuid.js';
import './volunteer_signup_page.css';

const label = (key, args) => LocalizationService.tr('VolunteerSignup.' + key, args);

function element(tag, value, className) {
    const node = document.createElement(tag);
    if (value !== undefined) node.textContent = value;
    if (className) node.className = className;
    return node;
}

function button(text, action, focus, className) {
    const node = element('button', text, className);
    node.dataset.focus = focus;
    node.type = 'button';
    node.addEventListener('click', action);
    return node;
}

// Build the localized schedule once per response. Filters only select rows.
function schedule(page) {
    const locale = LocalizationService.currentLocale;
    const timeZone = page.timezone || 'Europe/Prague';
    const date = options => new Intl.DateTimeFormat(locale, { timeZone, ...options });
    const day = date({ dateStyle: 'full' });
    const clock = date({ timeStyle: 'short' });
    const overnight = date({ month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
    const capacities = new Map();
    const rows = (page.shifts || []).map(shift => {
        const start = new Date(shift.start);
        const end = new Date(shift.end);
        const heading = day.format(start);
        if (!capacities.has(shift.available)) {
            capacities.set(shift.available, label('free', { count: formatDisplayNumber(shift.available, locale) }));
        }
        return {
            shift, heading, startsAt: start.getTime(), from: clock.format(start),
            to: (heading === day.format(end) ? clock : overnight).format(end),
            free: capacities.get(shift.available),
        };
    }).sort((a, b) => a.startsAt - b.startsAt);
    const days = [...new Set(rows.map(row => row.heading))];
    const types = [...new Set(rows.map(row => row.shift.type).filter(Boolean))].sort((a, b) => a.localeCompare(b, locale));
    const localZone = Intl.DateTimeFormat().resolvedOptions().timeZone;
    const zone = rows.length > 0 && localZone !== day.resolvedOptions().timeZone
        ? date({ timeZoneName: 'longGeneric' }).formatToParts(new Date(rows[0].shift.start))
            .find(part => part.type === 'timeZoneName')?.value : null;
    return { rows, days, types, zone };
}

function toggle(key, active, onChange) {
    const node = button(label(key), () => onChange(!active), key);
    node.setAttribute('aria-pressed', String(active));
    return node;
}

function filterField(key, values, active, onChange) {
    const field = element('label', label(key));
    const input = element('select');
    input.dataset.focus = key;
    for (const value of ['', ...values]) {
        const option = element('option', value || label('all'));
        option.value = value;
        input.append(option);
    }
    input.value = active;
    input.addEventListener('change', () => onChange(input.value));
    field.append(input);
    return field;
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
    const announcement = element('p', '', 'volunteer-signup-announcement');
    announcement.setAttribute('role', 'status');
    host.replaceChildren(surface, announcement);
    host.style.display = 'block';
    let page;
    let agenda;
    let feedback;
    let actor;
    let pending;
    let saving = false;
    let refreshing = false;
    let mineOnly = false;
    let availableOnly = false;
    let day = '';
    let type = '';
    let disposed = false;
    let generation = 0;
    let storageKey;
    let reloadTimer;
    let pointsHelp;

    async function reload() {
        const requested = ++generation;
        let accountSession, data, error;
        try {
            accountSession = personal ? null : (await client.auth.getSession()).data.session;
            ({ data, error } = await client.rpc(
                personal ? 'get_volunteer_signup_by_link' : 'get_public_volunteer_signup',
                personal ? { ...scope, ...credentials } : { ...scope, p_preview: preview },
            ));
        } catch {
            error = true;
        }
        if (disposed || requested !== generation) return;
        refreshing = false;
        if (error) {
            page = null;
            render('loadFailed');
            return;
        }
        const account = personal ? data?.linkId : accountSession?.user.id;
        if (account !== actor || !storageKey) {
            actor = account;
            feedback = null;
            mineOnly = availableOnly = false;
            day = type = '';
            storageKey = 'volunteer-signup:' + JSON.stringify([scope, actor]);
            pending = null;
            if (actor) {
                try { pending = JSON.parse(sessionStorage.getItem(storageKey)); }
                catch { /* The active in-memory request remains valid. */ }
            }
        }
        page = data;
        if (page && !page.personalLinkRequired) {
            try {
                agenda = schedule(page);
            } catch (error) {
                if (!(error instanceof RangeError)) throw error;
                page = null;
                render('loadFailed');
                return;
            }
            if (!agenda.days.includes(day)) day = '';
            if (!agenda.types.includes(type)) type = '';
        }
        render();
    }

    async function change(shift) {
        if (!actor || saving || refreshing || preview) return;
        if (!pending) {
            pending = { ...scope, p_shift: shift.id, p_command_id: randomUuid(), p_join: !shift.mine };
            try { sessionStorage.setItem(storageKey, JSON.stringify(pending)); }
            catch { /* In-memory retry still retains the exact request. */ }
        }
        const request = pending;
        const requestStorageKey = storageKey;
        saving = true;
        feedback = null;
        announcement.textContent = label('saving');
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
        if (disposed) return;
        if (requestStorageKey === storageKey) {
            feedback = { id: request.p_shift, message };
        }
        saving = false;
        refreshing = true;
        await reload();
        if (!disposed && feedback && page && !page.personalLinkRequired) {
            announcement.textContent = label(feedback.message);
        }
    }

    function openAccountLogin() {
        if (!document.querySelector('login-modal')) document.body.appendChild(document.createElement('login-modal'));
    }

    function showPointsHelp() {
        if (!pointsHelp) {
            pointsHelp = element('dialog', undefined, 'volunteer-points-help');
            pointsHelp.setAttribute('aria-labelledby', 'volunteer-points-help-title');
            const heading = element('h2', label('pointsHelpTitle'));
            heading.id = 'volunteer-points-help-title';
            const close = button(label('pointsHelpClose'), () => pointsHelp.close(), 'close-points-help');
            close.autofocus = true;
            pointsHelp.append(heading, element('p', label('pointsHelpDifficulty')),
                element('p', label('pointsHelpGoal')), element('p', label('pointsHelpSignup')), close);
            host.append(pointsHelp);
        }
        pointsHelp.showModal();
    }

    function render(state) {
        if (disposed) return;
        const focused = surface.contains(document.activeElement) ? document.activeElement.dataset.focus : null;
        const title = element('header', undefined, 'volunteer-signup-title');
        if (page?.title) title.append(element('p', label('publicTitle')));
        title.append(element('h1', page?.title || label('publicTitle')));
        surface.replaceChildren(title);
        surface.setAttribute('aria-busy', String(state === 'loading'));
        if (state || !page || page.personalLinkRequired) {
            const key = state || (page ? 'personalLinkRequired' : personal ? 'personalLinkInvalid' : 'closed');
            const notice = element('section', undefined, 'volunteer-signup-notice');
            notice.append(element('p', label(key)));
            if (state === 'loadFailed') notice.append(button(label('retry'), () => {
                render('loading');
                void reload();
            }, 'retry', 'signup-primary'));
            if (page?.personalLinkRequired && !actor) {
                notice.append(button(label('login'), openAccountLogin, 'login', 'signup-primary'));
            }
            surface.append(notice);
            announcement.textContent = label(key);
            if (focused) {
                const target = notice.querySelector('button') || notice;
                target.tabIndex = target === notice ? -1 : 0;
                target.dataset.focus = 'retry';
                target.focus();
            }
            return;
        }

        if (!saving && !refreshing) announcement.textContent = '';
        const { rows, days, types, zone } = agenda;
        const owned = rows.filter(row => row.shift.mine);
        const eligible = !preview && actor && page.eligible;
        const summary = element('section', undefined, 'volunteer-signup-summary');
        if (personal) summary.append(element('p', label('privateNotice')));
        if (preview) summary.append(element('p', label('preview')));
        if (!page.open) summary.append(element('p', label('closed')));
        else if (!preview && actor && !page.eligible) summary.append(element('p', label('ineligible')));
        if (zone) summary.append(element('p', zone));
        if (eligible && page.target) {
            const points = owned.reduce((sum, row) => sum + row.shift.points, 0);
            const goal = element('div', undefined, 'signup-goal');
            const progress = element('progress');
            progress.max = page.target;
            progress.value = points;
            progress.setAttribute('aria-label', label('goal'));
            goal.append(element('span', label('goal')), progress,
                element('strong', label('progress', { points, target: page.target })));
            if (points >= page.target) goal.append(element('span', label('goalMet')));
            summary.append(goal);
        }
        if (summary.childElementCount) surface.append(summary);

        const filters = element('section', undefined, 'volunteer-signup-filters');
        if (days.length > 1) filters.append(filterField('day', days, day, value => { day = value; render(); }));
        if (types.length > 1) filters.append(filterField('type', types, type, value => { type = value; render(); }));
        if (availableOnly || (rows.some(({ shift }) => !shift.mine && shift.available < 1)
            && rows.some(({ shift }) => !shift.started && shift.available > 0))) {
            filters.append(toggle('availableOnly', availableOnly, value => { availableOnly = value; render(); }));
        }
        if (!preview && (mineOnly || owned.length)) {
            filters.append(toggle('mine', mineOnly, value => { mineOnly = value; render(); }));
        }
        if (filters.childElementCount) surface.append(filters);

        const visible = rows.filter(({ shift, heading }) => (!mineOnly || shift.mine)
            && (!day || heading === day)
            && (!type || type === shift.type)
            && (!availableOnly || shift.mine || (!shift.started && shift.available > 0)));
        const list = element('section', undefined, 'volunteer-signup-list');
        let previousDay, group;
        const firstLogin = !actor && visible.find(({ shift }) => !shift.started && shift.available > 0);
        for (const [index, row] of visible.entries()) {
            const { heading } = row;
            if (heading !== previousDay) {
                const date = element('h2', heading);
                date.id = 'signup-day-' + index;
                group = element('section', undefined, 'volunteer-signup-day');
                group.setAttribute('aria-labelledby', date.id);
                list.append(date, group);
                previousDay = heading;
            }
            group.append(renderShift(row, index, group.getAttribute('aria-labelledby'), eligible, row === firstLogin));
        }
        if (!preview && pending && !visible.some(({ shift }) => shift.id === pending.p_shift)) {
            const notice = element('div', undefined, 'volunteer-signup-notice');
            appendRetry(notice, 'retry');
            surface.append(notice);
        } else if (!pending && feedback && !visible.some(({ shift }) => shift.id === feedback.id)) {
            surface.append(element('p', label(feedback.message), 'signup-feedback'));
        }
        if (!visible.length && (rows.length || page.open || preview)) {
            const empty = element('div', undefined, 'volunteer-signup-notice');
            empty.append(element('p', label('noOffers')));
            if (rows.length) empty.append(button(label('resetFilters'), () => {
                mineOnly = availableOnly = false;
                day = type = '';
                render();
            }, 'reset'));
            list.append(empty);
        }
        surface.append(list);
        if (focused) {
            const target = [...surface.querySelectorAll('[data-focus]')].find(node => node.dataset.focus === focused);
            if (target) target.focus({ preventScroll: true });
            else (filters.querySelector('button,select') || list.querySelector('button'))?.focus();
        }
    }

    function renderShift(row, index, dayId, eligible, showLoginHint) {
        const { shift, from, to } = row;
        const card = element('article');
        if (shift.mine) card.classList.add('signup-selected');
        const time = element('div', undefined, 'signup-time');
        const start = element('time', from);
        const end = element('time', to);
        start.dateTime = shift.start;
        end.dateTime = shift.end;
        time.append(start, ' - ', end);
        time.id = 'signup-time-' + index;
        const info = element('div', undefined, 'signup-info');
        const name = element('h3', shift.title);
        name.id = 'signup-title-' + index;
        card.setAttribute('aria-labelledby', name.id);
        info.append(name);
        const meta = [shift.place, shift.type, label(shift.difficulty)];
        const details = element('p', meta.filter(Boolean).join(' · '), 'signup-meta');
        if (shift.points) {
            const points = element('span', label(shift.points === 1 ? 'onePoint' : 'twoPoints'), 'signup-points');
            const help = button('ⓘ', showPointsHelp, 'points-help-' + shift.id, 'signup-points-info');
            help.setAttribute('aria-label', label('pointsHelpTitle'));
            help.setAttribute('aria-haspopup', 'dialog');
            points.append(help);
            details.append(' · ', points);
        }
        info.append(details);
        if (shift.description) info.append(element('p', shift.description, 'volunteer-signup-description'));
        const capacity = shift.available > 0 ? row.free : label('full');
        const status = element('strong', shift.mine ? label('joined') : shift.started
            ? label('started') : capacity, 'volunteer-signup-detail');
        if (!shift.mine && (shift.started || shift.available < 1)) status.classList.add('signup-full');
        card.append(time, info, status);
        const actionable = shift.mine || (page.open && shift.available > 0);
        const waiting = pending?.p_shift === shift.id || (refreshing && feedback?.id === shift.id);
        const action = element('div', undefined, 'signup-action');
        if (waiting && !preview) {
            appendRetry(action, shift.id);
        } else if (shift.started) {
            if (shift.mine) action.append(element('span', label('started')));
        } else if (!preview && actionable && (eligible || !actor)) {
            const key = !actor ? 'login' : shift.mine ? 'cancel' : 'join';
            const control = button(label(key), !actor ? openAccountLogin : () => void change(shift),
                shift.id, shift.mine ? 'signup-cancel' : 'signup-primary');
            control.disabled = !!pending || saving || refreshing;
            control.setAttribute('aria-describedby', [name.id, dayId, time.id].join(' '));
            action.append(control);
            if (showLoginHint) action.append(element('p', label('loginHint')));
        }
        if (action.childElementCount) card.append(action);
        if (!waiting && feedback?.id === shift.id && feedback.message !== 'joined') {
            card.append(element('p', label(feedback.message), 'signup-feedback'));
        }
        return card;
    }

    function appendRetry(container, focus) {
        if (saving || refreshing) {
            const status = element('span', label('saving'));
            status.tabIndex = -1;
            status.dataset.focus = focus;
            container.append(status);
        } else {
            container.append(element('p', label('unconfirmed')),
                button(label('retry'), () => void change(), focus, 'signup-primary'));
        }
    }

    const subscription = personal ? null : client.auth.onAuthStateChange((_, session) => {
        if (actor !== session?.user?.id) {
            generation++;
            page = null;
            render('loading');
        }
        clearTimeout(reloadTimer);
        reloadTimer = setTimeout(() => { if (!disposed) void reload(); }, 0);
    }).data.subscription;
    render('loading');
    await reload();
    return () => {
        disposed = true;
        clearTimeout(reloadTimer);
        subscription?.unsubscribe();
        pointsHelp?.remove();
        surface.remove();
        announcement.remove();
    };
}
