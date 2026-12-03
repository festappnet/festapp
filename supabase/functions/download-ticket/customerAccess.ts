/** Check capability shape before invoking the atomic document boundary. */
export function customerTicketDocumentArgs(
  request: { token?: unknown; orderId?: unknown; ticketId?: unknown },
): { p_token: string; p_order_id: number; p_ticket: number } | null {
  const { token, orderId, ticketId } = request;
  if (typeof token !== 'string' || !/^[a-f0-9]{64}$/.test(token) ||
      typeof orderId !== 'number' || !Number.isSafeInteger(orderId) || orderId <= 0 ||
      typeof ticketId !== 'number' || !Number.isSafeInteger(ticketId) || ticketId <= 0) return null;
  return { p_token: token, p_order_id: orderId, p_ticket: ticketId };
}
