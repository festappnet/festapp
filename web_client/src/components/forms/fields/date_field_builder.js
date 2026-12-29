import flatpickr from 'flatpickr';
import { renderRichHtml, html } from '../../../utils/html.js';
import { LocalizationService } from '../../../services/localization_service.js';
import { ThemeService } from '../../../services/theme_service.js';
import { FormStrings } from '../form_strings.js';
import { dateFieldDisplay } from './date_field_display.js';

function calendarDate(date) {
    return [
        String(date.getFullYear()).padStart(4, '0'),
        String(date.getMonth() + 1).padStart(2, '0'),
        String(date.getDate()).padStart(2, '0'),
    ].join('-');
}

function parseDate(text, monthFirst) {
    const iso = /^(\d{4})-(\d{1,2})-(\d{1,2})$/.exec(text);
    const local = /^(\d{1,2})\s*([./-])\s*(\d{1,2})\s*\2\s*(\d{4})\.?$/.exec(text);
    if (!iso && !local) return '';
    const [year, month, day] = iso ? iso.slice(1)
        : monthFirst ? [local[4], local[1], local[3]] : [local[4], local[3], local[1]];
    if (Number(year) === 0) return '';
    const canonical = `${year}-${month.padStart(2, '0')}-${day.padStart(2, '0')}`;
    const parsed = new Date(canonical);
    return Number.isFinite(parsed.getTime()) && parsed.toISOString().slice(0, 10) === canonical ? canonical : '';
}

export class DateFieldBuilder {
    static create(field, formModel, onInteraction) {
        const container = document.createElement('div');
        container.className = 'form-field-container birth-date-field';
        container.hidden = Boolean(field.isHidden);

        const label = document.createElement('label');
        label.className = 'form-field-label';
        label.textContent = field.title || FormStrings.fieldBirthDate;
        if (field.isRequired) {
            const star = document.createElement('span');
            star.className = 'required-star';
            star.setAttribute('aria-hidden', 'true');
            star.textContent = ' *';
            label.appendChild(star);
        }
        container.appendChild(label);

        const locale = LocalizationService.currentLocale;
        const display = dateFieldDisplay(locale, 'MM/DD/YYYY');
        const format = new Intl.DateTimeFormat(locale, {year: 'numeric', month: 'numeric', day: 'numeric', timeZone: 'UTC'});
        const monthFirst = format.formatToParts(new Date(Date.UTC(1990, 7, 21)))
            .find(part => part.type === 'day' || part.type === 'month')?.type === 'month';
        const id = `form-birth-date-${field.id}`;
        const details = [];
        if (field.description) {
            const description = document.createElement('div');
            description.id = `${id}-description`;
            description.className = 'form-field-description';
            description.innerHTML = renderRichHtml(field.description);
            container.appendChild(description);
            details.push(description.id);
        }

        const hint = document.createElement('div');
        hint.id = `${id}-hint`;
        hint.className = 'form-field-hint';
        hint.textContent = display.hint;
        details.push(hint.id);

        const input = document.createElement('input');
        input.id = id;
        input.className = 'form-control';
        input.type = 'text';
        input.autocomplete = `section-birthdate${String(field.id).replaceAll('_', 'x')} bday`;
        input.required = Boolean(field.isRequired);
        input.dataset.birthDateControl = '';
        input.dataset.validationFocus = '';
        input.setAttribute('aria-describedby', details.join(' '));
        label.htmlFor = id;

        const calendarButton = document.createElement('button');
        calendarButton.type = 'button';
        calendarButton.className = 'birth-date-calendar-button';
        calendarButton.setAttribute('aria-label', LocalizationService.tr('PersonFields.birthDateCalendar'));
        calendarButton.setAttribute('aria-expanded', 'false');
        calendarButton.innerHTML = html`<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor"
            stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
            <rect x="3" y="5" width="18" height="16" rx="2"></rect>
            <path d="M7 3v4m10-4v4M3 10h18"></path>
        </svg>`;

        // Only this input participates in the checkout payload.
        const value = document.createElement('input');
        value.type = 'hidden';
        value.name = String(field.id);
        value.validationControl = input;
        const warning = document.createElement('div');
        warning.className = 'birth-date-warning';
        warning.setAttribute('role', 'status');
        const error = document.createElement('div');
        error.className = 'form-field-error';

        const row = document.createElement('div');
        row.className = 'birth-date-entry';
        row.append(input, calendarButton);
        container.append(hint, row, value, warning, error);

        const minAge = Number(field.data?.min_year) || 0;
        const maxAge = Number(field.data?.max_year) || 0;
        const hard = field.data?.is_hard === true;
        const eventStart = formModel.start ? new Date(formModel.start) : new Date();
        const reference = Number.isFinite(eventStart.getTime()) ? eventStart : new Date();
        const ageBoundary = age => calendarDate(new Date(reference.getFullYear() - age, reference.getMonth(), reference.getDate()));
        const earliest = maxAge > 0 ? ageBoundary(maxAge) : '';
        const latest = minAge > 0 ? ageBoundary(minAge) : '';

        const update = () => {
            const text = input.value.trim();
            const iso = parseDate(text, monthFirst);
            let failure = '';
            let advice = '';
            value.validationErrorHtml = null;
            if (!text && field.isRequired) failure = FormStrings.fieldCannotBeEmpty;
            else if (text && (!iso || iso > calendarDate(new Date()))) failure = FormStrings.invalidFormat;
            else if (iso && ((earliest && iso < earliest) || (latest && iso > latest))) {
                const custom = String(field.data?.message ?? '').trim()
                    .replace('{minAge}', minAge).replace('{maxAge}', maxAge);
                const richMessage = renderRichHtml(custom);
                const content = document.createElement('template');
                content.innerHTML = richMessage;
                const plainMessage = content.content.textContent.trim();
                if (hard) {
                    failure = plainMessage || FormStrings.birthDateError(minAge, maxAge);
                    if (plainMessage) value.validationErrorHtml = richMessage;
                } else {
                    advice = plainMessage ? String(richMessage) : String(html`${FormStrings.birthDateWarning(minAge, maxAge)}`);
                }
            }
            input.setCustomValidity(failure);
            value.value = iso;
            if (warning.innerHTML !== advice) warning.innerHTML = advice;
            warning.style.color = advice ? ThemeService.warningColor : '';
        };

        value.setStoredDate = stored => {
            const iso = parseDate(String(stored ?? '').split('T')[0], monthFirst);
            input.value = iso ? format.format(new Date(iso)) : '';
            update();
        };
        value.setStoredDate(field.value ?? field.data?.default_value);

        const notify = () => {
            update();
            value.dispatchEvent(new Event('input', {bubbles: true}));
        };
        input.addEventListener('input', notify);
        input.addEventListener('change', notify);

        let picker;
        calendarButton.addEventListener('click', event => {
            if (picker?.isOpen) {
                picker.close();
                return;
            }
            if (!picker) {
                const anchor = document.createElement('input');
                anchor.hidden = true;
                anchor.tabIndex = -1;
                row.appendChild(anchor);
                picker = flatpickr(anchor, {
                    dateFormat: 'Y-m-d',
                    locale: display.locale,
                    clickOpens: false,
                    disableMobile: true,
                    static: true,
                    maxDate: 'today',
                    ignoredFocusElements: [calendarButton],
                    onOpen: (_, __, instance) => {
                        calendarButton.setAttribute('aria-expanded', 'true');
                        const days = instance.calendarContainer;
                        (days.querySelector('.selected') ?? days.querySelector('.today'))?.focus();
                    },
                    onClose: () => calendarButton.setAttribute('aria-expanded', 'false'),
                    onChange: (_, iso) => {
                        value.setStoredDate(iso);
                        notify();
                        calendarButton.focus();
                        onInteraction?.();
                    },
                });
                picker.calendarContainer.addEventListener('keydown', key => {
                    if (key.key === 'Escape') calendarButton.focus();
                });
            }
            picker.setDate(value.value, false);
            picker.open(event);
        });
        return container;
    }
}
