import {analyticsPayload} from './form_measurement_contract.js';
import {savedLocalMeasurementConsent} from './form_measurement_consent.js';
import {FormMeasurementRuntime} from './form_measurement_runtime.js';
import {FormMeasurementSession} from './form_measurement_session.js';

export function createPaymentReturnMeasurement(win) {
    let current;
    const published = new Set();

    return (serialized, readPolicy) => {
        let data, purchase;
        try {
            data = JSON.parse(serialized);
            if (typeof readPolicy === 'function' && /^[a-zA-Z0-9_-]+$/.test(data?.formLink ?? '')) {
                const {user_data, ...wire} = data.purchase ?? {};
                purchase = analyticsPayload(wire);
            }
        } catch { /* An older server or malformed result has no return measurement. */ }
        if (purchase?.event !== 'purchase' || purchase.payment_status !== 'paid' ||
            purchase.ecommerce?.payment_type !== 'card' || published.has(purchase.event_id)) {
            if (purchase?.event_id === current?.eventId) return;
            current?.dispose();
            current = null;
            return;
        }
        if (current?.eventId === purchase.event_id) return;
        current?.dispose();
        const model = {link:data.formLink,data:{},visibleFields:[]};
        const runtime = new FormMeasurementRuntime({win,model,includeNavigationAttribution:false});
        let notifyConsent;
        const session = new FormMeasurementSession({
            win,model,transport:runtime,entryAllowed:false,authorizedPaymentReturnPath:win.location.pathname,
            policySource:async () => {
                const policy = JSON.parse(await readPolicy());
                if (!policy) return null;
                const choice = savedLocalMeasurementConsent(policy, win);
                return choice.analytics || choice.marketing ? policy : null;
            },
            consentSource:{
                connect(policy, notify) {
                    notifyConsent = notify;
                    notify(savedLocalMeasurementConsent(policy, win));
                    return () => {notifyConsent = null;};
                },
                refresh(policy) {
                    notifyConsent?.(savedLocalMeasurementConsent(policy, win));
                },
            },
            onActive:() => {
                const choice = savedLocalMeasurementConsent(session.policy, win);
                if (published.has(purchase.event_id) || (!choice.analytics && !choice.marketing)) return;
                runtime.updateConsent(choice);
                session.record({page_type:'confirmation'});
                if (session.record({...purchase,meta_purchase_allowed:purchase.meta_purchase_allowed === true && choice.marketing}))
                    published.add(purchase.event_id);
            },
        });
        current = {eventId:purchase.event_id,dispose:()=>{session.dispose();runtime.destroy();}};
        if (session.entryAllowed) session.start();
    };
}

let update;
export function updatePaymentReturnMeasurement(serialized, readPolicy) {
    update ??= createPaymentReturnMeasurement(window);
    update(serialized, readPolicy);
}
