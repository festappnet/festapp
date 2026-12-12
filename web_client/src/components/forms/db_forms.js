import { SupabaseService } from '../../services/supabase_service.js';
import { FormModel } from './form_models.js';
import { productBuyerCapability } from './product_customization.js';

async function readConsent(name, link, timeoutMs) {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), timeoutMs);
    try {
        return await SupabaseService.publicCheckoutRpc(name, { p_form_link: link }, controller.signal);
    } finally {
        clearTimeout(timeout);
    }
}

export class DbForms {
    
    static get metaSecret() { return 'secret'; }
    static get metaForm() { return 'form'; }

    static async getFormByLink(link) {
        // Embedded browsers can leave a fetch pending indefinitely. Bound the
        // public read even when the transport does not settle after aborting.
        const controller = new AbortController();
        let timeout;
        let result;
        try {
            result = await Promise.race([
                SupabaseService.publicCheckoutRpc('get_form_by_link', {
                    input_data: {form_link: link, client_capabilities: ['cash_reservations', 'no_payment_deadline', 'form_pages_v1', productBuyerCapability, 'contribution_v1', 'contribution_settings_v1', 'contribution_currency_settings_v1']},
                }, controller.signal),
                new Promise((_, reject) => {
                    timeout = setTimeout(() => {
                        reject(new Error('Form loading timed out'));
                        controller.abort();
                    }, 20000);
                }),
            ]);
        } finally {
            clearTimeout(timeout);
        }
        const { data, error } = result;
        
        if (error) {
            throw new Error(error.message || 'Form loading failed');
        }
        
        if ([200, 400, 426].includes(data?.code)) {
            const model = new FormModel(data.data);
            // Capability errors may also render as closed, but a retry cannot open them.
            model.manuallyClosed = data.code !== 426 && !data.errorCode && model.isOpen === false;
            return model;
        }
        
        console.warn("Form fetch returned non-200 code:", data?.code, data?.message);
        return null;
    }

    static async getMetaPurchaseConsent(link) {
        const { data } = await readConsent('get_meta_purchase_consent', link, 1500);
        return data;
    }

    static async getMeasurementPolicy(link) {
        const {data, error} = await readConsent('get_form_measurement_policy', link, 8000);
        if (error) throw new Error('Measurement policy unavailable');
        return data;
    }

    static async getBlueprint(secret, formKey, blueprintId) {
        const { data, error } = await SupabaseService.publicCheckoutRpc('get_blueprint', {
            my_secret: secret,
            form_key: formKey,
            blueprint_id: blueprintId
        });

        if (error) {
            console.error("Error fetching blueprint:", error);
            throw new Error(error.message || 'Blueprint data unavailable');
        }

        if (data && data.code === 200 && data.data) {
            return data.data; // Return the inner data object
        }
        
        throw new Error(data?.message || 'Blueprint data unavailable');
    }

    static async selectSpot(formKey, secret, spotId, selecting) {
        const { data, error } = await SupabaseService.publicCheckoutRpc('select_spot', {
            form_key: formKey,
            secret_id: secret,
            spot_id: spotId,
            selecting: selecting
        });

        if (error) {
            console.error("Error selecting spot:", error);
            throw new Error(error.message);
        }

        if (data && data.code !== 200) {
            const rejection = new Error(data.message || data.reason || 'Selection failed');
            rejection.reservationRejected = true;
            rejection.reason = data.reason; rejection.issues = data.issues;
            throw rejection;
        }
        
        return data.data ?? data;
    }
}
