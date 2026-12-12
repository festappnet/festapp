import type { PreparedEmail } from "./emailDelivery.ts";

export type OrganizerOrderSender = {
  id: string;
  address: string;
  challenge: string;
  verifiedAt: string;
  organizerRevision: number;
};

export function isOrganizerOrderEmailKind(kind: string): boolean {
  return [
    "order_confirmation",
    "order_reminder",
    "order_payment_notice",
    "order_update",
    "order_storno",
    "order_tickets",
  ].includes(kind);
}

export async function prepareOrganizerOrderSender(
  message: PreparedEmail,
  row: { message_id: string; lease_token: string; message_kind: string },
  rpc: (name: string, args: Record<string, unknown>) => Promise<any>,
): Promise<PreparedEmail> {
  if (!isOrganizerOrderEmailKind(row.message_kind)) return message;
  const resolution = await rpc(
    "get_organizer_order_email_sender",
    { p_message: row.message_id, p_token: row.lease_token },
  );
  const sender: OrganizerOrderSender | null = resolution?.sender ?? null;
  if (!sender) return message;
  return {
    ...message,
    from: sender.address,
    organizerOrderSender: { ...sender, platformFrom: message.from },
  };
}

export function sameOrganizerOrderSender(
  snapshot: OrganizerOrderSender,
  active: OrganizerOrderSender | null,
): boolean {
  return active !== null && active.id === snapshot.id &&
    active.address === snapshot.address && active.challenge === snapshot.challenge &&
    active.verifiedAt === snapshot.verifiedAt &&
    active.organizerRevision === snapshot.organizerRevision;
}
