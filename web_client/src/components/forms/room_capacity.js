import { SupabaseService } from '../../services/supabase_service.js';
import { LocalizationService } from '../../services/localization_service.js';
import { isEmbed } from '../../services/embed_context.js';
import { revealEmbedStep } from '../../services/embed_bridge.js';

export function roomCapacityMessage(code) {
    const key = {
        ROOM_SEX_REQUIRED: 'roomSexRequired',
        ROOM_CAPACITY_EXCEEDED: 'roomCapacityExceeded',
        ROOM_TOO_MANY_BEDS: 'roomTooManyBeds',
        pending: 'roomCheckPending',
    }[code] ?? 'roomCheckFailed';
    return LocalizationService.tr(`Inventory.${key}`);
}

export function getRoomSelections(session) {
    const options = new Set(session.formModel.relatedFields
        .flatMap(field => field.subFields ?? [])
        .flatMap(field => field.options ?? [])
        .filter(option => option.requiresRoomSex)
        .map(option => String(option.id)));

    if (!options.size || session.formModel.registrationMode === 'waitlist') return [];
    return session.state.tickets.map(ticket => ({
        sex: ticket.fields.find(answer => Object.hasOwn(answer, 'sex'))?.sex ?? null,
        products: ticket.fields.flatMap(answer => {
            const value = answer.product_type;
            if (value == null) return [];
            const ids = Array.isArray(value) ? value.map(String) : String(value).split('|');
            return ids.filter(id => options.has(id));
        }),
    }));
}

export class RoomCapacityCheck {
    #timer;
    #pending;
    #result;
    #signature;

    constructor(form, session, offerScope = null) {
        this.form = form;
        this.session = session;
        this.offerScope = offerScope;
        this.status = document.createElement('p');
        this.status.setAttribute('role', 'status');
        this.status.hidden = true;
        this.status.tabIndex = -1;
        const ticketField = form.querySelector('.ticket-field');
        if (ticketField) ticketField.before(this.status);
        else form.prepend(this.status);

        session.addEventListener('state-changed', () => this.schedule());
        this.schedule();
    }

    schedule() {
        clearTimeout(this.#timer);
        this.#timer = setTimeout(() => this.check(), 120);
    }

    show(code, focus = false) {
        this.status.hidden = !code;
        this.status.textContent = code ? roomCapacityMessage(code) : '';
        if (code && focus) {
            const step = this.status.closest('[data-form-step]');
            if (step?.hidden) {
                const {CustomEvent} = this.form.ownerDocument.defaultView;
                this.form.dispatchEvent(new CustomEvent('form-reveal-field', {detail: this.status}));
            }
            if (step && isEmbed()) revealEmbedStep(this.status, {block: 'nearest'});
            else this.status.focus();
        }
    }

    async check(force = false, canFocus = () => true) {
        const people = getRoomSelections(this.session);
        const signature = JSON.stringify(people);
        if (!people.some(person => person.products.length)) {
            this.#pending?.abort();
            this.#signature = signature;
            this.#result = true;
            this.show(null);
            return true;
        }
        if (!force && signature === this.#signature) return this.#result;
        this.#signature = signature;
        this.#pending?.abort();
        this.#result = false;

        const missing = people.findIndex(person => person.products.length && !['male', 'female'].includes(person.sex));
        if (missing >= 0) {
            this.show('ROOM_SEX_REQUIRED', force && canFocus());
            return false;
        }
        this.show('pending');
        const request = new AbortController();
        this.#pending = request;
        const timeout = setTimeout(() => request.abort(), 8000);
        let code;
        try {
            const { data, error } = await SupabaseService.publicCheckoutRpc('check_form_room_capacity', {
                p_form_key: this.session.formModel.key,
                p_people: people,
                ...(this.offerScope?.offerId ? {
                    p_offer_id: this.offerScope.offerId,
                    p_offer_token: this.offerScope.token,
                } : {}),
            }, request.signal);
            code = data?.available === true && !error ? null : (data?.errorCode ?? 'failed');
        } catch {
            code = 'failed';
        } finally {
            clearTimeout(timeout);
        }
        if (this.#pending !== request || !this.form.isConnected ||
            JSON.stringify(getRoomSelections(this.session)) !== signature) return false;
        this.#pending = null;
        this.#result = !code;
        this.show(code, force && canFocus());
        return this.#result;
    }
}
