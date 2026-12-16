// Existing payment, order access and Wallet envelopes share this key with email.
const payloadWorkers = new Set([
  'apple-wallet', 'auth-email-hook', 'buyer-email', 'confirm-account-deletion',
  'customer-order-access', 'customer-order-changes', 'google-auth-callback',
  'google-auth-complete', 'google-auth-start', 'manage-member-access', 'newsletter',
  'organizer-contact', 'payment-checkout', 'payment-connect', 'payment-reconcile',
  'payment-return', 'payment-webhook', 'process-email-queue', 'register',
  'request-account-deletion', 'sale-opening-notifications', 'send-app-links',
  'send-email', 'send-reset-password-link', 'send-ticket-order', 'stripe-checkout',
  'stripe-connect', 'stripe-connect-callback', 'stripe-reconcile', 'stripe-return',
  'stripe-webhook', 'sync-ticket-wallet', 'ticket-wallet', 'waitlist-commands',
]);

// Limit these workers to caller inputs, plus the rate cache writer credential.
const callerScopedWorkers = new Set([
  'fetch-http-data', 'probe-complianz', 'report-exchange-rates',
]);
const callerScopedEnvironment = new Set([
  'SUPABASE_URL', 'SUPABASE_ANON_KEY', 'SUPABASE_FUNCTION_SLUG',
  'DENO_TLS_CA_STORE',
]);

/** Limit provider, application and database credentials to their worker owners. */
export function emailWorkerEnvironment(
  service: string,
  environment: Record<string, string>,
): Array<[string, string]> {
  if (callerScopedWorkers.has(service)) {
    return Object.entries(environment).filter(([name]) =>
      callerScopedEnvironment.has(name) ||
      (service === 'report-exchange-rates' && name === 'SUPABASE_SERVICE_ROLE_KEY')
    );
  }
  const control = ['bank-sync-manage', 'bank-sync-reconcile'].includes(service);
  return Object.entries(environment).filter(([name]) => {
    if (['APPLE_WALLET_CREDENTIALS','APPLE_WALLET_WEB_SERVICE_URL'].includes(name)) return ['ticket-wallet','sync-ticket-wallet','apple-wallet'].includes(service);
    if (name === 'TICKET_WALLET_ALLOWED_ORIGINS') return service === 'ticket-wallet';
    if (name === 'GOOGLE_WALLET_SERVICE_ACCOUNT') return ['ticket-wallet','sync-ticket-wallet'].includes(service);
    if (name === 'GOOGLE_WALLET_ALLOWED_ORIGINS') return service === 'ticket-wallet';
    if (name.startsWith('SALE_OPENING_TURNSTILE_')) return service === 'sale-opening-notifications';
    if (name === 'FESTAPP_MCP_TENANTS_JSON') return service === 'mcp-session-exchange';
    if (name === 'ASSET_CLEANUP_SERVICE_SECRET') return service === 'confirm-account-deletion';
    if (name === 'TICKET_FONT_SERVICE_SECRET') return ['download-ticket', 'preview-ticket-layout', 'process-email-queue', 'ticket-transfer'].includes(service);
    if (name.startsWith('FESTAPP_MONITORING_')) return false;
    if (name === 'EMAIL_PAYLOAD_KEY') return payloadWorkers.has(service);
    if (service === 'buyer-email' && (name === 'AUTH_EMAIL_HOOK_SECRET' || name === 'EMAIL_SNS_TOPIC_ARN')) return false;
    if (name.startsWith('EMAIL_SES_PROVISIONER_')) return service === 'organizer-email-sender';
    if (service === 'organizer-email-sender' && ['EMAIL_SES_REGION', 'EMAIL_SES_ACCOUNT_ID'].includes(name)) return true;
    if (['WEBMAIL_TRANSPORT_TOKEN', 'WEBMAIL_WORKSPACE_ORGANIZATION'].includes(name)) return service === 'webmail-transport';
    if (name.startsWith('WEBMAIL_STORAGE_')) return service === 'process-email-queue';
    if (name.startsWith('EMAIL_SES_') || name === 'NEWSLETTER_UNSUBSCRIBE_URL') {
      return service === 'process-email-queue';
    }
    if (name.startsWith('BANKSYNC_CONTROL_KEY')) return control;
    if (name === 'BANKSYNC_TENANT_ADMIN_KEY') return control || service === 'fetch-transactions' || service === 'notification-center-maintain';
    if (name === 'BANKSYNC_WEBHOOK_SECRET') return service === 'bank-sync-webhook';
    return true;
  });
}
