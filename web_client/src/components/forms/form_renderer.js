import { EmailSuffixConfirmation } from './email_suffix_confirmation.js';
import { FormStrings } from './form_strings.js';
import { WaitlistStrings } from './waitlist_strings.js';
import { CommonStrings } from '../shared/common_strings.js';
import { FormFieldBuilder } from './fields/form_field_builder.js';
import { isEmbed } from '../../services/embed_context.js';
import { revealEmbedStep } from '../../services/embed_bridge.js';
import { FormValidator } from './form_validator.js';
import { html, renderRichHtml } from '../../utils/html.js';

export class FormRenderer {
    
    static render(container, session, formModel, showPreview, callbacks) {
        const pages = formModel.pages || [];
        const finishLabel = pages.length
            ? FormStrings.reviewAnswers
            : formModel.offerBundle
            ? WaitlistStrings.text(formModel.selectedTicketIds?.length === 1 ? 'acceptOne' : 'accept', formModel.communicationTone)
            : FormStrings.buttonContinue;
        // All field widgets stay mounted so seat selection, participant widgets and
        // browser autofill retain their normal checkout bindings between steps.
        container.innerHTML = html`
            <div class="form-wrapper ${formModel.isCardDesign ? 'is-card-design' : ''}">
                ${formModel.demoSimulation ? html`<p role="status" class="demo-form-notice">${FormStrings.demoNotice}</p>` : ''}
                ${showPreview ? html`<div style="width:100%; color:black; background:orange; padding:8px; margin-bottom:16px; text-align:center; font-weight:bold; font-size:13px;">${FormStrings.previewMode}</div>` : ''}
                
                ${formModel.header ? html`<div class="form-header">${renderRichHtml(this._optimizeLcp(formModel.header))}</div>` : ''}
                
                ${formModel.description ? html`<div class="form-description">${renderRichHtml(formModel.description)}</div>` : ''}

                <form id="dynamic-form" novalidate>
                    <!-- Fields will be appended here -->
                    <div id="fields-container"></div>

                    <div class="form-actions ${pages.length ? 'form-actions--steps' : ''}">
                        ${pages.length > 1 ? html`<button type="button" class="btn form-step-back">${FormStrings.pageBack}</button>` : ''}
                        <button type="submit" class="btn btn-primary btn-submit">${finishLabel}</button>
                    </div>
                </form>
            </div>
        `;

        const form = container.querySelector('#dynamic-form');
        const fieldsContainer = form.querySelector('#fields-container');

        // Append Fields (FormFieldBuilder still returns Nodes)
        const appendField = (target, field) => {
            const definition = session?.state?.fields?.has(String(field.id))
                ? { ...field, value: session.state.fields.get(String(field.id)) } : field;
            const fieldComponent = FormFieldBuilder.createFormField(definition, formModel, session, callbacks.onInteraction);
            target.appendChild(fieldComponent);
        };
        if (pages.length) {
            pages.forEach((page, index) => {
                const step = document.createElement('section');
                step.dataset.formStep = index;
                step.innerHTML = html`
                    <p id="form-step-progress-${index}" class="form-step-progress" aria-current="step">${FormStrings.pageProgress(index, pages.length)}</p>
                    <h2 tabindex="-1" aria-describedby="form-step-progress-${index}">${page.title}</h2>
                    ${page.description ? html`<p class="form-step-description">${page.description}</p>` : ''}
                `;
                page.fields.forEach(field => appendField(step, field));
                fieldsContainer.appendChild(step);
            });
        } else {
            (formModel.displayFields || formModel.visibleFields).forEach(field => appendField(fieldsContainer, field));
        }
        const goTo = (index, focus = true) => {
            session.activePage = index;
            for (const step of fieldsContainer.querySelectorAll('[data-form-step]')) {
                step.hidden = Number(step.dataset.formStep) !== index;
                if (!step.hidden && focus) {
                    const heading = step.querySelector('h2');
                    const progress = step.querySelector('.form-step-progress');
                    if (isEmbed()) {
                        revealEmbedStep(progress, {focusTarget: heading});
                    } else {
                        heading.focus({preventScroll: true});
                        progress.scrollIntoView?.({block: 'start'});
                    }
                }
            }
            const back = form.querySelector('.form-step-back');
            if (back) back.hidden = index === 0;
            form.querySelector('.btn-submit').textContent =
                index < pages.length - 1 ? FormStrings.pageNext : finishLabel;
        };
        if (pages.length) {
            goTo(session.activePage, false);
            form.querySelector('.form-step-back')?.addEventListener('click', () => goTo(session.activePage - 1));
            form.addEventListener('form-reveal-field', event => {
                const step = event.detail.closest('[data-form-step]');
                if (step) goTo(Number(step.dataset.formStep), false);
            });
        }
        
        if (session) EmailSuffixConfirmation.install(form, session.emailSuffixConfirmations, session);

        let advancing = false;
        form.addEventListener('submit', async event => {
            event.preventDefault();
            if (advancing) return;
            const index = session?.activePage;
            if (index < pages.length - 1) {
                const step = form.querySelector(`[data-form-step="${index}"]`);
                const page = pages[index];
                if (!FormValidator.validateAndShowErrors(form, formModel, session, {step, pageId: page.id})) return;
                if (page.fields.some(field => field.type === 'ticket') && callbacks.checkParticipants) {
                    advancing = true;
                    try {
                        if (!await callbacks.checkParticipants(step)) return;
                    } finally {
                        advancing = false;
                    }
                    if (!form.isConnected || session.activePage !== index) return;
                }
                callbacks.onInteraction?.();
                goTo(index + 1);
                return;
            }
            callbacks.onSubmit?.(form, formModel);
        });

        const updateHandler = (e) => {
            if(callbacks.onInput) callbacks.onInput(e, form, formModel);
            // Blur also synchronizes email state, but does not change an answer.
            if (e.isTrusted && (e.type === 'input' || e.type === 'change')) callbacks.onInteraction?.();
        };
        form.addEventListener('input', updateHandler);
        form.addEventListener('blur', e => {
            if (e.target.type === 'email') updateHandler(e);
        }, true);
        // Change event needed for some inputs
        form.addEventListener('change', updateHandler);
    }

    static _optimizeLcp(htmlContent) {
        if (!htmlContent) return htmlContent;
        // Inject fetchpriority="high" into the first img tag
        // Simple regex replace for the first occurrence
        return htmlContent.replace(/<img\s/, '<img fetchpriority="high" ');
    }

    // _renderHeader helper removed as it is now inlined in render() template
}
