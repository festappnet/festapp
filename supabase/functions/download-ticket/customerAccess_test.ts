import { assertEquals } from 'jsr:@std/assert@1';
import { customerTicketDocumentArgs } from './customerAccess.ts';

const request = { token: 'a'.repeat(64), orderId: 1, ticketId: 7 };

Deno.test('customer download requires a well-formed capability and exact order and ticket', () => {
  for (const input of [{ticketId:7}, {...request,token:'bad'}, {...request,orderId:0},
    {...request,ticketId:-1}, {...request,ticketId:1.5}]) {
    assertEquals(customerTicketDocumentArgs(input), null);
  }
  assertEquals(customerTicketDocumentArgs(request), {
    p_token: request.token, p_order_id: 1, p_ticket: 7,
  });
});
