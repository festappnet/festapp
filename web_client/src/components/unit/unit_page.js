import { AppConfig } from '../../app_config.js';
import { Component } from '../base/component.js';
import { DbOccasions } from '../occasion/db_occasions.js';
import { OccasionCard } from '../occasion/occasion_card.js';
import { classifyOccasions, groupPastOccasionsByYear } from '../occasion/catalog.js';
import { getDateFilter } from './catalog_dates.js';
import { UnitStrings } from './unit_strings.js';
import './unit_page.css';

export class UnitPage extends Component {
    constructor(hostId, { eventDiscovery = false } = {}) {
        super(hostId);
        this.eventDiscovery = eventDiscovery;
        this.dateRange = 'all';
        this.allOccasions = [];
        this.searchInput = null;
        this.hasLoaded = false;
        this.requestId = 0;
    }

    init(searchId) {
        this.searchInput = document.getElementById(searchId);
        if (!this.searchInput) return;
        this.searchInput.placeholder = UnitStrings.search + '...';
        this.searchInput.setAttribute('aria-label', UnitStrings.search);
        this.onSearch = (e) => this.filter(e.target.value);
        this.searchInput.addEventListener('input', this.onSearch);
        const clearBtn = document.getElementById('clear-search');
        if (clearBtn) {
            clearBtn.setAttribute('aria-label', UnitStrings.clearSearch);
            clearBtn.onclick = () => this.clearSearch();
        }
    }

    clearSearch() {
        if (this.searchInput) this.searchInput.value = '';
        this.filter('');
        this.searchInput?.focus();
    }

    showStatus(message, retry = false) {
        this.host.querySelector('[data-catalog-status]')?.remove();
        const status = document.createElement('div');
        status.dataset.catalogStatus = '';
        status.className = 'catalog-status';
        const text = document.createElement('p');
        text.setAttribute('role', 'status');
        text.textContent = message;
        status.appendChild(text);
        if (retry) {
            const button = document.createElement('button');
            button.type = 'button';
            button.textContent = UnitStrings.retry;
            button.onclick = () => this.loadOccasions(this.orgId, this.unitId);
            status.appendChild(button);
        }
        this.host.prepend(status);
    }

    async loadOccasions(orgId, unitId = null) {
        this.unitId = unitId;
        this.orgId = orgId;
        const requestId = ++this.requestId;
        this.host.querySelector('[data-catalog-status]')?.remove();
        const status = document.createElement('div');
        status.dataset.catalogStatus = '';
        status.className = 'sp-loader';
        status.setAttribute('role', 'status');
        status.setAttribute('aria-label', UnitStrings.loading);
        this.host.prepend(status);
        try {
            const catalogue = await DbOccasions.getPublicCatalogue(orgId, unitId);
            if (requestId !== this.requestId || !this.host.isConnected) return;
            this.allOccasions = catalogue.occasions;
            const heading = document.getElementById('unit-introduction');
            if (heading) {
                heading.hidden = !unitId || !catalogue.title;
                heading.querySelector('h1').textContent = unitId ? catalogue.title || '' : '';
                heading.querySelector('p').textContent = UnitStrings.organizerEvents;
            }
            if (unitId && catalogue.title) document.title = `${catalogue.title} | ${AppConfig.appName}`;
            this.hasLoaded = true;
            const query = new URLSearchParams(window.location.search).get('q');
            if (query && this.searchInput && !this.searchInput.value) this.searchInput.value = query;
            this.filter(this.searchInput?.value || '');
        } catch (e) {
            if (requestId !== this.requestId || !this.host.isConnected) return;
            console.error('UnitPage.loadOccasions failed:', e);
            this.showStatus(this.host.querySelector('a') ? UnitStrings.refreshFailed : UnitStrings.loadFailed, true);
        }
    }

    // Called when leaving this route, so pending requests cannot overwrite another page.
    clear() {
        ++this.requestId;
        if (this.searchInput && this.onSearch) this.searchInput.removeEventListener('input', this.onSearch);
        const clearBtn = document.getElementById('clear-search');
        if (clearBtn) clearBtn.onclick = null;
        this.controls?.remove();
        this.controls = null;
        super.clear();
    }

    filter(term) {
        const clearBtn = document.getElementById('clear-search');
        if (clearBtn) clearBtn.style.display = term ? 'block' : 'none';
        // The server-rendered catalogue remains usable until the first successful refresh.
        if (!this.hasLoaded) return;
        const norm = str => (str || '').toLowerCase().normalize('NFD').replace(/[\u0300-\u036f]/g, '');
        const query = norm(term).trim();
        const filtered = query ? this.allOccasions.filter(o => norm(o.title).includes(query)) : this.allOccasions;
        this.render(filtered, Boolean(query));
    }

    render(occasions, isSearch = false) {
        // Rendering is not disposal: keep search handlers and request generation intact.
        super.clear();
        if (this.eventDiscovery) {
            this.renderDiscovery(occasions, isSearch);
            return;
        }
        if (!occasions?.length) {
            this.showStatus(isSearch ? UnitStrings.noSearchResults : UnitStrings.emptyCatalogue);
            if (isSearch) {
                this.addStatusAction(UnitStrings.clearSearch, () => this.clearSearch());
            }
            return;
        }
        const { present, upcoming, past, undated } = classifyOccasions(occasions);
        if (!present.length && !upcoming.length && !undated.length && !isSearch) this.showStatus(UnitStrings.onlyArchive);
        if (present.length) this.renderSection(UnitStrings.happeningNow, present, true);
        if (upcoming.length) this.renderSection(UnitStrings.upcomingEvents, upcoming);
        if (undated.length) this.renderSection(UnitStrings.otherEvents, undated);
        if (past.length) this.renderSection(UnitStrings.pastEvents, past, false, true);
    }

    setDateRange(range) {
        this.dateRange = range;
        this.filter(this.searchInput?.value || '');
    }

    renderControls(hasArchive) {
        if (!this.controls) {
            const controls = document.createElement('div');
            controls.className = 'catalog-controls';
            const ranges = document.createElement('div');
            ranges.className = 'catalog-ranges';
            ranges.setAttribute('role', 'group');
            ranges.setAttribute('aria-label', UnitStrings.dateFilter);
            for (const [range, label] of Object.entries(UnitStrings.dateRanges)) {
                const button = document.createElement('button');
                button.type = 'button';
                button.dataset.range = range;
                button.textContent = label;
                button.onclick = () => this.setDateRange(range);
                ranges.appendChild(button);
            }
            const archiveLink = document.createElement('a');
            archiveLink.className = 'catalog-archive-link';
            archiveLink.href = '#past-events';
            archiveLink.textContent = UnitStrings.pastEvents;
            controls.append(ranges, archiveLink);
            this.host.before(controls);
            this.controls = controls;
        }
        this.controls.querySelector('a').hidden = !hasArchive;
        for (const button of this.controls.querySelectorAll('button')) {
            button.setAttribute('aria-pressed', String(button.dataset.range === this.dateRange));
        }
    }

    renderDiscovery(occasions, isSearch) {
        const now = Date.now();
        const { present, upcoming, past, undated } = classifyOccasions(occasions, now);
        this.renderControls(past.length > 0);
        const matchesDate = getDateFilter(this.dateRange, now);
        const current = present.filter(matchesDate);
        const next = upcoming.filter(matchesDate);
        const other = this.dateRange === 'all' ? undated : [];
        if (current.length) this.renderSection(UnitStrings.happeningNow, current, true);
        if (next.length) this.renderSection(UnitStrings.upcomingEvents, next);
        if (other.length) this.renderSection(UnitStrings.otherEvents, other);

        if (!current.length && !next.length && !other.length) {
            if (this.dateRange !== 'all') {
                this.showStatus(UnitStrings.emptyDateRange[this.dateRange]);
                this.addStatusAction(UnitStrings.showUpcoming, () => {
                    this.setDateRange('all');
                    this.controls.querySelector('[data-range="all"]').focus();
                });
            } else if (past.length) {
                this.showStatus(isSearch ? UnitStrings.onlyArchivedMatches : UnitStrings.onlyArchive);
            } else if (isSearch) {
                this.showStatus(UnitStrings.noSearchResults);
                this.addStatusAction(UnitStrings.clearSearch, () => this.clearSearch());
            } else {
                this.showStatus(UnitStrings.emptyCatalogue);
            }
        }
        if (past.length) this.renderSection(UnitStrings.pastEvents, past, false, true, !isSearch);
    }

    addStatusAction(label, action) {
        const button = document.createElement('button');
        button.type = 'button';
        button.textContent = label;
        button.onclick = action;
        this.host.querySelector('[data-catalog-status]').appendChild(button);
    }

    renderSection(title, list, isPresent = false, isPast = false, previewArchive = false) {
        const section = document.createElement('section');
        section.className = isPast ? 'catalog-archive' : 'catalog-section';
        const titleEl = document.createElement('h2');
        titleEl.className = 'section-title';
        titleEl.textContent = title;
        section.appendChild(titleEl);
        if (isPast && this.eventDiscovery) section.id = 'past-events';
        if (previewArchive && list.length > 4) {
            section.appendChild(this.createGrid(list.slice(0, 4), false, true));
            const details = document.createElement('details');
            details.className = 'catalog-archive-more';
            const summary = document.createElement('summary');
            summary.textContent = UnitStrings.showAllPast;
            details.appendChild(summary);
            this.appendEventCards(details, list.slice(4), false, true);
            section.appendChild(details);
        } else {
            this.appendEventCards(section, list, isPresent, isPast);
        }
        this.host.appendChild(section);
    }

    appendEventCards(host, list, isPresent, isPast) {
        const years = isPast ? groupPastOccasionsByYear(list) : [];
        if (years.length) {
            years.forEach(({ year, occasions }) => {
                const heading = document.createElement('h3');
                heading.className = 'catalog-year-title';
                heading.textContent = String(year);
                host.appendChild(heading);
                host.appendChild(this.createGrid(occasions, isPresent, isPast));
            });
        } else {
            host.appendChild(this.createGrid(list, isPresent, isPast));
        }
    }

    createGrid(list, isPresent, isPast) {
        const grid = document.createElement('div');
        grid.className = 'catalog-grid';
        list.forEach(oc => grid.appendChild(OccasionCard.create(oc, isPresent, isPast)));
        return grid;
    }
}
