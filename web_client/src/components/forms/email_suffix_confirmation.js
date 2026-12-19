import { isEmbed } from '../../services/embed_context.js';
import { revealEmbedStep } from '../../services/embed_bridge.js';
import { isValidEmail } from '../../logic/email_address.js';
import { classifyEmailDomainSuffix, suggestedEmailDomain } from '../../logic/email_domain_suffix.js';
import { FormStrings } from './form_strings.js';

// One map per session, separate from payload and blocking validation errors.
export class EmailSuffixConfirmation {
    static eligible(input, {includeOtherPages = false} = {}) {
        if (input.type !== 'email' || input.disabled || input.readOnly) return false;
        const view = input.ownerDocument.defaultView;
        for (let node = input; node; node = node.parentElement) {
            if (includeOtherPages && node.hidden && 'formStep' in node.dataset) continue;
            if (node.hidden || view.getComputedStyle(node).display === 'none' || view.getComputedStyle(node).visibility === 'hidden') return false;
        }
        return !input.matches(':disabled');
    }

    static key(input, session) {
        if (input.dataset.subId != null) {
            const ticket = session?.state?.tickets?.[Number(input.dataset.index)];
            return `ticket:${ticket?.id ?? input.dataset.index}:${input.dataset.subId}`;
        }
        return `field:${input.name || input.id}`;
    }

    static refresh(input, states, session, show = false, syntaxValid = input => input.validity.valid && isValidEmail(input.value), eligibility) {
        const key = this.key(input, session);
        let state = states.get(key);
        if (!state) { state = { value: input.value, confirmed: false, visible: false }; states.set(key, state); }
        if (state.value !== input.value) { state.value = input.value; state.confirmed = false; }
        if (show) state.visible = true;
        const result = classifyEmailDomainSuffix(input.value);
        const valid = this.eligible(input, eligibility) && input.value.trim() !== '' && syntaxValid(input);
        const suggestion = valid && suggestedEmailDomain(input.value);
        const needsConfirmation = valid && result.status === 'unrecognizedSuffix' && !state.confirmed;
        let warning = input.parentElement.querySelector('[data-email-suffix-warning]');
        if (!warning) {
            warning = input.ownerDocument.createElement('div');
            warning.dataset.emailSuffixWarning = '';
            warning.id = `${input.id || input.name}-suffix-warning`;
            const text = input.ownerDocument.createElement('p');
            text.setAttribute('role', 'status');
            text.setAttribute('aria-live', 'polite');
            const confirm = input.ownerDocument.createElement('button');
            confirm.type = 'button';
            confirm.className = 'btn btn-secondary';
            confirm.addEventListener('click', () => {
                // Re-read the value so a stale UI never confirms a newer value.
                const current = states.get(this.key(input, session));
                if (current?.value !== input.value || !this.eligible(input)) { this.refresh(input, states, session, false, syntaxValid); return; }
                const domain = suggestedEmailDomain(input.value);
                if (domain) {
                    input.value = input.value.slice(0, input.value.lastIndexOf('@') + 1) + domain;
                    input.dispatchEvent(new input.ownerDocument.defaultView.Event('input', { bubbles: true }));
                } else {
                    current.confirmed = true;
                }
                this.refresh(input, states, session, false, syntaxValid);
                input.focus({preventScroll: true});
            });
            warning.append(text, confirm);
            input.after(warning);
            const descriptions = new Set((input.getAttribute('aria-describedby') || '').split(/\s+/).filter(Boolean));
            descriptions.add(warning.id);
            input.setAttribute('aria-describedby', [...descriptions].join(' '));
        }
        const visible = Boolean(suggestion) || (needsConfirmation && state.visible);
        const label = suggestion ? FormStrings.emailDomainSuggestion(suggestion) : FormStrings.emailSuffixConfirm;
        if (warning.lastElementChild.textContent !== label) warning.lastElementChild.textContent = label;
        if (warning.hidden !== !visible) warning.hidden = !visible;
        const message = visible && !suggestion ? FormStrings.emailSuffixWarning(result.suffix, session?.formModel?.communicationTone === 'informal') : '';
        if (warning.firstElementChild.textContent !== message) warning.firstElementChild.textContent = message;
        return needsConfirmation;
    }

    static install(form, states, session, syntaxValid) {
        const refreshAll = () => form.querySelectorAll('input[type="email"]').forEach(input => this.refresh(input, states, session, false, syntaxValid));
        for (const event of ['input', 'change', 'blur']) form.addEventListener(event, e => {
            if (e.target.type !== 'email') return;
            if (event !== 'blur') {
                const state = states.get(this.key(e.target, session));
                if (state) state.visible = false;
            }
            this.refresh(e.target, states, session, event === 'blur', syntaxValid);
        }, event === 'blur');
        refreshAll();
        // Ticket widgets can replace controls while the enclosing session survives.
        const Observer = form.ownerDocument.defaultView.MutationObserver;
        const observer = new Observer(refreshAll);
        observer.observe(form, { childList: true, subtree: true });
        return () => observer.disconnect();
    }

    static validate(form, states, session, syntaxValid) {
        const includeOtherPages = form.tagName === 'FORM' && Boolean(session?.formModel?.pages?.length);
        for (const input of form.querySelectorAll('input[type="email"]')) {
            if (this.refresh(input, states, session, true, syntaxValid, {includeOtherPages})) {
                const warning = input.parentElement.querySelector('[data-email-suffix-warning]');
                if (includeOtherPages && input.closest('[data-form-step][hidden]')) {
                    const {CustomEvent} = input.ownerDocument.defaultView;
                    form.dispatchEvent(new CustomEvent('form-reveal-field', {detail: input}));
                }
                if (isEmbed()) revealEmbedStep(warning, {block: 'nearest'});
                else warning.scrollIntoView?.({ block: 'center', behavior: 'smooth' });
                warning.querySelector('button').focus({preventScroll: true});
                return false;
            }
        }
        return true;
    }
}
