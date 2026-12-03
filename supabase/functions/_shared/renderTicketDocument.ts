import { Buffer } from "node:buffer";
import { boundDocumentInput, boundDocumentOutput, documentLimits } from "./documentLimits.ts";
import { prepareTicketRenderer } from "./ticketGeneration.ts";

export async function renderTicketDocument(document: any) {
  const limits = documentLimits(document);
  boundDocumentInput(document, limits.inputBytes);
  const { ticket, occasion, order_data } = document;
  const render = await prepareTicketRenderer(occasion, ticket, order_data);
  const { bytes } = await render(ticket);
  boundDocumentOutput(bytes, 1, limits);
  return {
    file: Buffer.from(bytes).toString("base64"),
    filename: `ticket_${ticket.ticket_symbol}.pdf`,
  };
}
