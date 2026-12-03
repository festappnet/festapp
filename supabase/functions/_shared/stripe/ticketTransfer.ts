import { paymentFact } from "./facts.ts";
import { record, StripeBoundaryError, type CheckoutSnapshot, type VerifiedStripeEvent } from "./provider.ts";
import type { StripePaymentsDependencies } from "../payments/connectors/stripe.ts";
import { ticketTransferFormUrl } from "../ticketTransferInvitation.ts";

const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
type Landing = { webLink: string; formLink: string };

async function context(transferId: string, deps: StripePaymentsDependencies) {
  const value = record(await deps.rpc("ticket_resale_stripe_context", {
    p_transfer: transferId,
  }));
  if (value.transferId !== transferId || value.livemode !== deps.livemode) {
    throw new StripeBoundaryError("stripe_transfer_context_invalid");
  }
  return value;
}

function checkoutSnapshot(
  transferId: string,
  current: Record<string, unknown>,
  destination?: Landing,
): CheckoutSnapshot {
  if (
    !uuid.test(transferId) || typeof current.accountId !== "string" ||
    typeof current.currency !== "string" || typeof current.amountMinor !== "number" ||
    typeof current.livemode !== "boolean" ||
    typeof current.expiresAt !== "string" || typeof current.createdAt !== "string"
  ) throw new StripeBoundaryError("stripe_transfer_context_invalid");
  const url = destination && ticketTransferFormUrl(destination);
  url?.searchParams.set("ticket-transfer-return", "1");
  return {
    attemptId: transferId,
    accountId: current.accountId,
    livemode: current.livemode,
    amountMinor: current.amountMinor,
    currency: current.currency,
    orderReference: "Festapp - ticket resale",
    createdAt: Math.floor(Date.parse(current.createdAt) / 1000),
    expiresAt: Math.floor(Date.parse(current.expiresAt) / 1000),
    idempotencyKey: "festapp:resale:" + transferId,
    purpose: "ticket_transfer",
    returnUrl: url?.href,
  };
}

async function applySession(
  session: Record<string, unknown>,
  snapshot: CheckoutSnapshot,
  deps: StripePaymentsDependencies,
) {
  if (record(session.metadata).festapp_ticket_transfer !== snapshot.attemptId) {
    throw new StripeBoundaryError("stripe_transfer_session_mismatch");
  }
  const fact = paymentFact(snapshot, session);
  if (!fact) return false;
  const charge = record(record(session.payment_intent).latest_charge);
  for (const reason of [
    ...(charge.refunded === true ||
      (typeof charge.amount_refunded === "number" && charge.amount_refunded > 0) ? ["refund"] : []),
    ...(charge.disputed === true ? ["dispute"] : []),
  ]) {
    await deps.rpc("record_ticket_resale_stripe_review", {
      p_transfer: snapshot.attemptId,
      p_account: snapshot.accountId,
      p_livemode: snapshot.livemode,
      p_intent: fact.providerId,
      p_reason: reason,
      p_session: session.id,
    });
  }
  const balance = record(charge.balance_transaction);
  const fee = balance.currency === snapshot.currency.toLowerCase() &&
      typeof balance.fee === "number" && Number.isSafeInteger(balance.fee) && balance.fee >= 0
    ? balance.fee
    : null;
  await deps.rpc("record_ticket_resale_stripe_payment", {
    p_transfer: snapshot.attemptId,
    p_account: snapshot.accountId,
    p_livemode: snapshot.livemode,
    p_session: session.id,
    p_intent: fact.providerId,
    p_amount_minor: fact.amountMinor,
    p_currency: fact.currency,
    p_paid_at: new Date(fact.occurredAt * 1000).toISOString(),
    p_processor_fee_minor: fee,
  });
  return true;
}

async function bind(sessionId: unknown, snapshot: CheckoutSnapshot, deps: StripePaymentsDependencies) {
  await deps.rpc("bind_ticket_resale_stripe_session", {
    p_transfer: snapshot.attemptId,
    p_account: snapshot.accountId,
    p_livemode: snapshot.livemode,
    p_session: sessionId,
  });
}

export async function ticketTransferStripeCheckout(
  transferId: string,
  destination: Landing,
  open: boolean,
  deps: StripePaymentsDependencies,
): Promise<{ checkoutUrl?: string; refreshed: boolean }> {
  const current = await context(transferId, deps);
  const snapshot = checkoutSnapshot(transferId, current, destination);
  let session: Record<string, unknown>;
  if (typeof current.sessionId === "string") {
    session = await deps.provider.session(snapshot, current.sessionId);
  } else if (open && current.canCreate === true) {
    await deps.verifyPlatform();
    session = await deps.provider.createOrRecoverSession(snapshot);
    if (record(session.metadata).festapp_ticket_transfer !== transferId) {
      throw new StripeBoundaryError("stripe_transfer_session_mismatch");
    }
    await bind(session.id, snapshot, deps);
  } else {
    return { refreshed: false };
  }
  const refreshed = await applySession(session, snapshot, deps);
  if (session.status !== "open" || typeof session.url !== "string") return { refreshed };
  const url = new URL(session.url);
  if (url.protocol !== "https:" || url.host !== "checkout.stripe.com" ||
      url.username || url.password) throw new StripeBoundaryError("stripe_transfer_url_invalid");
  return { checkoutUrl: url.href, refreshed };
}

/** The webhook caller authenticates the original Stripe bytes first. */
export async function observeTicketTransferStripeWebhook(
  event: VerifiedStripeEvent,
  deps: StripePaymentsDependencies,
): Promise<boolean> {
  const object = event.data.object;
  let transferId = record(object.metadata).festapp_ticket_transfer;
  const checkoutEvent = object.object === "checkout.session" &&
    ["checkout.session.completed", "checkout.session.async_payment_succeeded"].includes(event.type);
  const reviewEvent = ["charge.refunded", "refund.created", "refund.updated",
    "charge.dispute.created", "charge.dispute.updated", "charge.dispute.closed"].includes(event.type);
  if (reviewEvent && (typeof transferId !== "string" || !uuid.test(transferId)) &&
      typeof object.payment_intent === "string") {
    transferId = await deps.rpc("find_ticket_resale_stripe_transfer", {
      p_account: event.account,
      p_livemode: event.livemode,
      p_intent: object.payment_intent,
    });
  }
  if (typeof transferId !== "string" || !uuid.test(transferId)) return false;
  if (!checkoutEvent && !reviewEvent) return true;
  const current = await context(transferId, deps);
  const snapshot = checkoutSnapshot(transferId, current);
  const sessionId = checkoutEvent ? object.id : current.sessionId;
  if (snapshot.accountId !== event.account || snapshot.livemode !== event.livemode ||
      typeof sessionId !== "string" ||
      (current.sessionId != null && current.sessionId !== sessionId)) {
    throw new StripeBoundaryError("stripe_transfer_session_mismatch");
  }
  const session = await deps.provider.session(snapshot, sessionId);
  if (record(session.metadata).festapp_ticket_transfer !== transferId) {
    throw new StripeBoundaryError("stripe_transfer_session_mismatch");
  }
  await bind(session.id, snapshot, deps);
  await applySession(session, snapshot, deps);
  return true;
}
