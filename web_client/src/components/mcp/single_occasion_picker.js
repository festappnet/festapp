import { LocalizationService } from '../../services/localization_service.js';

function searchKey(value) {
    return value.normalize('NFD').replace(/\p{M}/gu, '').toLocaleLowerCase(LocalizationService.currentLocale);
}

export function renderSingleOccasionPicker({ fieldset, add, text, occasions, units = [], selectedId, query, onSearch, onSelect }) {
    add('legend', text('chooseSingleOccasion'), fieldset);
    if (!occasions.length) {
        add('p', text('noAvailableEvents'), fieldset);
        return;
    }
    const searchable = occasions.length > 5;
    let search;
    if (searchable) {
        const label = add('label', text('searchEvents'), fieldset);
        label.htmlFor = 'mcp-event-search';
        search = add('input', '', fieldset);
        search.type = 'search';
        search.id = label.htmlFor;
        search.value = query;
        search.autocomplete = 'off';
    }

    const list = add('div', '', fieldset);
    list.className = 'mcp-event-list';
    const compare = new Intl.Collator(LocalizationService.currentLocale, { sensitivity: 'base', numeric: true }).compare;
    const unitNames = new Map(units.map(unit => [unit.id, unit.title]));
    const titleCounts = new Map();
    const groups = new Map();
    for (const event of occasions) {
        titleCounts.set(event.title, (titleCounts.get(event.title) || 0) + 1);
        if (!groups.has(event.unitId)) {
            const organizer = unitNames.get(event.unitId) || (event.unitId == null ? text('otherEvents') : `${text('organizer')} #${event.unitId}`);
            groups.set(event.unitId, { organizer, events: [] });
        }
        groups.get(event.unitId).events.push(event);
    }
    const rowsByGroup = [];
    let selectedLabel;
    for (const { organizer, events } of [...groups.values()].sort((a, b) => compare(a.organizer, b.organizer))) {
        const group = add('div', '', list);
        group.className = 'mcp-event-group';
        const heading = add('h3', organizer, group);
        heading.id = `mcp-event-group-${rowsByGroup.length}`;
        group.setAttribute('role', 'group');
        group.setAttribute('aria-labelledby', heading.id);
        const rows = [];
        for (const event of events.sort((a, b) => compare(a.title, b.title) || a.id - b.id)) {
            const title = titleCounts.get(event.title) > 1 ? `${event.title} #${event.id}` : event.title;
            const label = add('label', '', group);
            label.className = 'mcp-event-row';
            const radio = add('input', '', label);
            radio.type = 'radio';
            radio.name = 'occasion';
            radio.value = String(event.id);
            radio.checked = selectedId === event.id;
            radio.required = true;
            add('span', title, label);
            const fullTitle = `${title} · ${organizer}`;
            if (radio.checked) selectedLabel = fullTitle;
            radio.addEventListener('change', () => {
                if (!radio.checked) return;
                selectedLabel = fullTitle;
                onSelect(event.id);
                updateStatus();
            });
            rows.push({ label, radio, key: searchKey(`${title} ${organizer}`) });
        }
        rowsByGroup.push({ group, rows });
    }

    const status = add('div', '', fieldset);
    status.className = 'mcp-event-status';
    status.setAttribute('role', 'status');
    let matchCount = occasions.length;
    function updateStatus() {
        const parts = [];
        if (search?.value.trim()) parts.push(matchCount ? text('matchingEvents', { count: matchCount }) : text('noMatchingEvents'));
        if (searchable && selectedLabel) parts.push(text('selectedEvent').replace('{event}', () => selectedLabel));
        status.textContent = parts.join(' · ');
    }
    function filter() {
        const terms = searchKey(search?.value.trim() || '').split(/\s+/u);
        matchCount = 0;
        for (const { group, rows } of rowsByGroup) {
            let matches = 0;
            for (const { label, radio, key } of rows) {
                const visible = terms.every(term => key.includes(term));
                label.hidden = !visible;
                radio.disabled = !visible;
                if (visible) matches++;
            }
            group.hidden = matches === 0;
            matchCount += matches;
        }
        list.hidden = matchCount === 0;
        list.scrollTop = 0;
        updateStatus();
    }
    search?.addEventListener('input', () => {
        onSearch(search.value);
        filter();
    });
    filter();
}
