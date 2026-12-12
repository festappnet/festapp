import { FormStrings } from '../form_strings.js';
import { html, renderRichHtml } from '../../../utils/html.js';

export class NotAvailableWidget {
    static render(container, formModel) {
        const wrapper = document.createElement('div');
        wrapper.className = 'not-available-widget';

        const description = formModel.headerOff || FormStrings.reservationUnavailableMessage;
        wrapper.innerHTML = html`
            <i class="material-icons not-available-icon">event_busy</i>
            <div class="not-available-title">${FormStrings.reservationUnavailable}</div>
            <div class="not-available-message">${renderRichHtml(description)}</div>
        `;
        container.appendChild(wrapper);
    }
}
