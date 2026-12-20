import { prepareOrganizerOrderSender } from "./organizerOrderSender.ts";
import { newsletterUnsubscribeUrl, renderNewsletter, type NewsletterContext, type NewsletterDraft } from "./newsletterEmail.ts";
import { type BuyerDraft, type BuyerEmailContext, buyerNoticeSender, renderBuyerEmail } from "./buyerEmail.ts";
import { openEmail } from "./emailPayload.ts";
import { renderOrderEmail } from "./orderEmailRendering.ts";
import {
  measurementApprovalEmail,
  metaCapiApprovalEmail,
} from "./measurementApprovalEmail.ts";
import { renderAdminNotificationEmail } from "./adminNotificationEmail.ts";
import { providerPaymentSubstitutions } from "./orderEmailPresentation.ts";
import { paymentRegistry } from "./payments/runtime.ts";
import { renderSaleOpeningEmail } from "./saleOpeningEmail.ts";
import { escapeEmailHtml, overviewRequiredLinks } from "./emailActionLink.ts";
import {
  organizerSenderVerifiedEmail,
  unitVerificationApprovedEmail,
  unitVerificationEmail,
} from "./unitVerificationEmail.ts";
import {
  orderEmailOverviewContext,
  overviewEmailSubstitutions,
} from "./orderEmailOverview.ts";
import { firstLoginEmail } from "./firstLoginEmail.ts";
import { type PreparedEmail, renderEmail } from "./emailDelivery.ts";
import { prepareWalletEmail } from "./ticketWalletEmail.ts";
import { prepareTicketDelivery } from "./ticketDelivery.ts";
import { ticketEmailSubstitutions } from "./ticketEmail.ts";
import { getTicketOrderConfirmationTemplate } from "../send-email/getTicketOrderConfirmationTemplate.ts";
import { getTicketOrderReminderTemplate } from "../send-email/getTicketOrderReminderTemplate.ts";
import { getTicketOrderPaidTemplate } from "../send-email/getTicketOrderPaidTemplate.ts";
import { getTicketOrderUpdateTemplate } from "../send-email/getTicketOrderUpdateTemplate.ts";
import { getTicketOrderStornoTemplate } from "../send-email/getTicketOrderStornoTemplate.ts";
import { safeClickTracking } from "./emailTracking.ts";
import { emailRpc } from "./emailQueueClient.ts";
import { renderWebmail, renderWebmailDigest } from "./webmailDelivery.ts";
import { renderWaitlistEmail } from "./waitlistEmailRenderer.ts";
export type EmailRow = {
  message_id: string;
  message_kind: string;
  code: string;
  data: any;
  recipient: string;
  recipient_user?: string | null;
  organization: number | null;
  occasion: number;
  unit: number;
  order_id: number;
  lease_token: string;
  attempt_id: string;
  prepared: Record<string, string> | null;
};
const recoveryNoticeCopy: Record<string, [string, string]> = {
  cs: [
    "Zahájili jsme obnovu zabezpečení účtu",
    "Pokud jste o obnovu nepožádali, obraťte se na podporu Festappu.",
  ],
  sk: [
    "Začali sme obnovu zabezpečenia účtu",
    "Ak ste o obnovu nepožiadali, kontaktujte podporu Festappu.",
  ],
  en: [
    "Account security recovery has started",
    "If you did not request recovery, contact Festapp support.",
  ],
  de: [
    "Die Wiederherstellung der Kontosicherheit wurde gestartet",
    "Wenn Sie die Wiederherstellung nicht angefordert haben, wenden Sie sich an den Festapp-Support.",
  ],
  es: [
    "Se ha iniciado la recuperación de la seguridad de la cuenta",
    "Si no solicitaste la recuperación, contacta con el equipo de soporte de Festapp.",
  ],
  pl: [
    "Rozpoczęto odzyskiwanie zabezpieczeń konta",
    "Jeśli nie proszono o odzyskiwanie, skontaktuj się z pomocą Festapp.",
  ],
  uk: [
    "Розпочато відновлення безпеки облікового запису",
    "Якщо ви не запитували відновлення, зверніться до підтримки Festapp.",
  ],
};

const factorChangeNoticeCopy: Record<string, [added: string, removed: string, message: string]> = {
  cs: ["Byl přidán způsob ověření", "Ověřovací faktor byl odebrán", "Pokud jste změnu neprovedli, obraťte se na podporu Festappu."],
  sk: ["Bol pridaný spôsob overenia", "Overovací faktor bol odstránený", "Ak ste zmenu nevykonali, kontaktujte podporu Festappu."],
  en: ["A verification method was added", "A verification factor was removed", "If you did not make this change, contact Festapp support."],
  de: ["Eine Bestätigungsmethode wurde hinzugefügt", "Ein Anmeldefaktor wurde entfernt", "Wenn Sie diese Änderung nicht vorgenommen haben, wenden Sie sich an den Festapp-Support."],
  es: ["Se añadió un método de verificación", "Se eliminó un factor de verificación", "Si no hiciste este cambio, contacta con el equipo de soporte de Festapp."],
  pl: ["Dodano metodę weryfikacji", "Usunięto metodę weryfikacji", "Jeśli to nie Twoja zmiana, skontaktuj się z pomocą Festapp."],
  uk: ["Додано спосіб підтвердження", "Фактор перевірки видалено", "Якщо ви не вносили цю зміну, зверніться до підтримки Festapp."],
};

const gmailAccountMergedCopy: Record<string, [string, string, string]> = {
  cs: ["Vaše účty ve Festappu byly sloučeny", "Přihlaste se pomocí hesla novějšího účtu.", "Přihlašovací adresa"],
  sk: ["Vaše účty vo Festappe boli zlúčené", "Prihláste sa pomocou hesla novšieho účtu.", "Prihlasovacia adresa"],
  en: ["Your Festapp accounts were merged", "Sign in with the password for your newer account.", "Sign-in address"],
  de: ["Ihre Festapp-Konten wurden zusammengeführt", "Melden Sie sich mit dem Passwort Ihres neueren Kontos an.", "Anmeldeadresse"],
  es: ["Tus cuentas de Festapp se han fusionado", "Inicia sesión con la contraseña de tu cuenta más reciente.", "Dirección de inicio de sesión"],
  pl: ["Twoje konta w Festapp zostały połączone", "Zaloguj się hasłem do nowszego konta.", "Adres logowania"],
  uk: ["Ваші облікові записи Festapp об’єднано", "Увійдіть за допомогою пароля від новішого облікового запису.", "Адреса для входу"],
};

const enrollmentNoticeCopy = {
  cs: ["K účtu byla přidána passkey", "Účet", "Platforma", "Metoda", "Ověřovací aplikace", "Bezpečnostní klíč"],
  sk: ["K účtu bol pridaný passkey", "Účet", "Platforma", "Metóda", "Overovacia aplikácia", "Bezpečnostný kľúč"],
  en: ["A passkey was added to your account", "Account", "Platform", "Method", "Authenticator app", "Security key"],
  de: ["Ein Passkey wurde zu Ihrem Konto hinzugefügt", "Konto", "Plattform", "Methode", "Authenticator-App", "Sicherheitsschlüssel"],
  es: ["Se añadió una llave de acceso a tu cuenta", "Cuenta", "Plataforma", "Método", "Aplicación de autenticación", "Llave de seguridad"],
  pl: ["Do konta dodano klucz dostępu", "Konto", "Platforma", "Metoda", "Aplikacja uwierzytelniająca", "Klucz bezpieczeństwa"],
  uk: ["До облікового запису додано ключ доступу", "Обліковий запис", "Платформа", "Метод", "Застосунок для автентифікації", "Ключ безпеки"],
} as const;

function enrollmentNoticeDetails(lang: string, data: EmailRow["data"]) {
  const copy = Object.hasOwn(enrollmentNoticeCopy, lang)
    ? enrollmentNoticeCopy[lang as keyof typeof enrollmentNoticeCopy] : enrollmentNoticeCopy.cs;
  const [passkeySubject, accountLabel, platformLabel, methodLabel, totp, securityKey] = copy;
  const origin = typeof data?.origin === "string" ? URL.parse(data.origin) : null;
  const platform = origin?.protocol === "https:" && origin.origin === data.origin ? origin.host : "";
  const method = data?.method;
  const methodName = method === "passkey" ? "Passkey" : method === "totp" ? totp
    : method === "webauthn" ? securityKey : "";
  const fields = [[accountLabel, data?.account_email], [platformLabel, platform], [methodLabel, methodName]];
  return {
    subject: method === "passkey" ? passkeySubject : null,
    platform,
    html: fields.filter(([, value]) => typeof value === "string" && value)
      .map(([label, value]) => `<p><strong>${label}:</strong> ${escapeEmailHtml(value)}</p>`).join(""),
  };
}

export async function renderQueuedEmail(
  input: EmailRow,
  buyerContextRpc = emailRpc,
): Promise<{ prepared: PreparedEmail; postAction: Record<string, unknown> }> {
  if (input.message_kind === "webmail_unread_digest") {
    const current = await buyerContextRpc("get_organizer_order_email_sender", {
      p_message: input.message_id, p_token: input.lease_token,
    });
    if (!input.recipient_user || !current?.sender || !input.organization) throw new Error("webmail_digest_unavailable");
    return { prepared: renderWebmailDigest(input.data, input.organization, input.recipient, current.sender, escapeEmailHtml), postAction: {} };
  }
  if (input.message_kind === "webmail") {
    const context = await buyerContextRpc("get_webmail_render_context", {
      p_message: input.message_id, p_token: input.lease_token,
    });
    if (!context) throw new Error("webmail_intent_invalid");
    return { prepared: await renderWebmail(context, input.recipient), postAction: {} };
  }
  if (input.message_kind === "newsletter") {
    const context: (NewsletterContext & {
      content: Record<string, string>;
      test: boolean;
      token: string;
      activityAllowed: boolean;
    }) | null = await buyerContextRpc("get_newsletter_render_context", {
      p_message: input.message_id,
      p_token: input.lease_token,
    });
    if (!context) throw new Error("newsletter_intent_invalid");
    const draft = await openEmail<NewsletterDraft>(context.content);
    const open = !context.test && context.activityAllowed &&
      !!Deno.env.get("EMAIL_SES_NEWSLETTER_OPEN_SET");
    // Authored wrappers can contain links. Only a link-free wrapper and a
    // validated generated public action qualify for the click-enabled set.
    const click = open && !!Deno.env.get("EMAIL_SES_NEWSLETTER_ENGAGEMENT_SET") &&
      !/\bhref\s*=|<\s*(?:a|area)\b/i.test(context.wrapperHtml ?? "") &&
      !!draft.action && safeClickTracking(
        `<a href="${draft.action.url}">Action</a>`,
        (Deno.env.get("EMAIL_SAFE_CLICK_ORIGINS") ?? "").split(",").filter(Boolean),
      );
    return {
      prepared: renderNewsletter(draft, { ...context, trackAction: !!click },
        input.recipient, context.test ? null : newsletterUnsubscribeUrl(context.token, context.locale), context.test),
      postAction: { tracking_policy: click ? "engagement" : open ? "open" : "disabled" },
    };
  }
  if (input.message_kind === "buyer_notice") {
    const context: (BuyerEmailContext & { content: Record<string, string>; test: boolean }) | null =
      await buyerContextRpc("get_buyer_email_render_context", {
        p_message: input.message_id, p_token: input.lease_token,
      });
    if (!context) throw new Error("buyer_email_intent_invalid");
    const rendered = renderBuyerEmail(await openEmail<BuyerDraft>(context.content), context, context.test);
    return {
      prepared: {
        from: buyerNoticeSender(),
        to: input.recipient, replyTo: rendered.replyTo, subject: rendered.subject,
        html: rendered.html, attachments: [],
        ...(rendered.text ? { text: rendered.text } : {}),
      },
      postAction: { tracking_policy: "disabled" },
    };
  }
  if (input.message_kind === "admin_notification_digest") {
    if (!input.recipient_user || input.organization !== null) {
      throw new Error("notification_scope_invalid");
    }
    return await renderAdminNotificationEmail({
      ...input,
      recipient_user: input.recipient_user,
    });
  }
  if (input.organization === null) {
    throw new Error("email_tenant_scope_required");
  }
  const row = { ...input, organization: input.organization };
  if (row.message_kind === "sale_opening_opened") {
    return await renderSaleOpeningEmail(row);
  }
  if (["waitlist_confirmation", "waitlist_offer"].includes(row.message_kind)) {
    return await renderWaitlistEmail(row);
  }
  if (row.message_kind === "custom" && ["PASSKEY_RECOVERY_CONFIRM", "PASSKEY_RECOVERY_REPLACE"].includes(row.code)) {
    const replace = row.code === "PASSKEY_RECOVERY_REPLACE";
    const url = URL.parse(String(row.data?.link ?? ""));
    if (!url || url.protocol !== "https:" || url.pathname !== "/login" ||
      !/^#(confirm-key|replace-key)=[A-Za-z0-9_-]{43}$/.test(url.hash)) throw new Error("invalid_recovery_link");
    const [confirm, create, body] = row.data?.lang === "sk"
      ? ["Potvrdiť e-mail na obnovu", "Vytvoriť nový kľúč", "Odkaz platí 15 minút. Ak ste o obnovu nežiadali, kontaktujte správcu."]
      : row.data?.lang === "en"
      ? ["Confirm recovery email", "Create a new passkey", "This link expires in 15 minutes. Contact your administrator if you did not request recovery."]
      : ["Potvrdit e-mail pro obnovu", "Vytvořit nový klíč", "Odkaz platí 15 minut. Pokud jste o obnovu nežádali, kontaktujte správce."];
    const subject = replace ? create : confirm;
    const sender = Deno.env.get("DEFAULT_EMAIL") ?? "";
    return {
      prepared: {
        from: `Festapp <${sender}>`, to: row.recipient, replyTo: sender, subject,
        html: `<p><a href="${escapeEmailHtml(url.href)}">${subject}</a></p><p>${body}</p>`, attachments: [],
      },
      postAction: { tracking_policy: "disabled" },
    };
  }
  if (row.message_kind === "custom" && [
    "ACCOUNT_MFA_RECOVERY_STARTED", "ACCOUNT_MFA_FACTOR_REMOVED", "ACCOUNT_PASSKEY_REMOVED", "ACCOUNT_MFA_METHOD_ADDED",
  ].includes(row.code)) {
    const lang = String(row.data?.lang ?? "cs");
    const recovery = Object.hasOwn(recoveryNoticeCopy, lang) ? recoveryNoticeCopy[lang] : recoveryNoticeCopy.cs;
    const [added, removed, changeMessage] = Object.hasOwn(factorChangeNoticeCopy, lang) ? factorChangeNoticeCopy[lang] : factorChangeNoticeCopy.cs;
    const [baseSubject, message] = row.code === "ACCOUNT_MFA_RECOVERY_STARTED" ? recovery
      : [row.code === "ACCOUNT_MFA_METHOD_ADDED" ? added : removed, changeMessage];
    const details = row.code === "ACCOUNT_MFA_METHOD_ADDED"
      ? enrollmentNoticeDetails(lang, row.data) : null;
    const noticeSubject = details?.subject ?? baseSubject;
    const subject = details?.platform ? `${noticeSubject} · ${details.platform}` : noticeSubject;
    const sender = Deno.env.get("DEFAULT_EMAIL") ?? "";
    return {
      prepared: {
        from: `Festapp <${sender}>`, to: row.recipient, replyTo: sender,
        subject, html: `<h2>${escapeEmailHtml(subject)}</h2>${details?.html ?? ""}<p>${message}</p>`, attachments: [],
      },
      postAction: { tracking_policy: "disabled" },
    };
  }
  if (row.message_kind === "custom" && row.code === "GMAIL_ACCOUNT_MERGED") {
    const lang = String(row.data?.lang ?? "cs");
    const [subject, message, addressLabel] = Object.hasOwn(gmailAccountMergedCopy, lang)
      ? gmailAccountMergedCopy[lang] : gmailAccountMergedCopy.cs;
    const sender = Deno.env.get("DEFAULT_EMAIL") ?? "";
    return {
      prepared: {
        from: `Festapp <${sender}>`, to: row.recipient, replyTo: sender,
        subject,
        html: `<h2>${subject}</h2><p>${message}</p><p>${addressLabel}: ${escapeEmailHtml(row.recipient)}</p>`,
        attachments: [],
      },
      postAction: { tracking_policy: "disabled" },
    };
  }
  if (row.message_kind === "custom" && row.code === "NEW_USER_FIRST_LOGIN") {
    return {
      prepared: firstLoginEmail(
        row.recipient,
        row.data,
        Deno.env.get("DEFAULT_EMAIL") ?? "",
      ),
      postAction: { tracking_policy: "disabled" },
    };
  }
  if (
    row.message_kind === "custom" &&
    (row.code === "UNIT_VERIFICATION_REQUEST" ||
      row.code === "UNIT_VERIFICATION_APPROVED")
  ) {
    const render = row.code === "UNIT_VERIFICATION_APPROVED"
      ? unitVerificationApprovedEmail
      : unitVerificationEmail;
    return {
      prepared: render(
        row.recipient,
        row.data,
        Deno.env.get("DEFAULT_EMAIL") ?? "",
      ),
      postAction: { tracking_policy: "disabled" },
    };
  }
  if (row.message_kind === "custom" && row.code === "ORGANIZER_SENDER_VERIFIED") {
    return {
      prepared: organizerSenderVerifiedEmail(
        row.recipient,
        row.data,
        Deno.env.get("DEFAULT_EMAIL") ?? "",
      ),
      postAction: { tracking_policy: "disabled" },
    };
  }
  if (row.message_kind === "custom" && row.code === "MEASUREMENT_APPROVAL_REQUEST") {
    return {
      prepared: measurementApprovalEmail(
        row.recipient,
        row.data,
        Deno.env.get("DEFAULT_EMAIL") ?? "",
      ),
      postAction: { tracking_policy: "disabled" },
    };
  }
  if (row.message_kind === "custom" && row.code === "META_CAPI_APPROVAL_REQUEST") {
    return {
      prepared: metaCapiApprovalEmail(
        row.recipient,
        row.data,
        Deno.env.get("DEFAULT_EMAIL") ?? "",
      ),
      postAction: { tracking_policy: "disabled" },
    };
  }
  if (row.message_kind === "order_tickets") {
    const result = await emailRpc("get_order_details_for_email", {
      p_order_id: row.order_id,
    });
    if (result.code !== 200) throw new Error("ticket_order_unavailable");
    const { order, occasion, reply_to } = result.data;
    const delivery = await prepareTicketDelivery(
      occasion,
      order.data,
      await emailRpc("get_order_delivery_tickets_v1", { p_order_id: row.order_id }),
      async (...args) => {
        const { prepareTicketRenderer } = await import("./ticketGeneration.ts");
        return await prepareTicketRenderer(...args);
      },
    );
    // Read before optional preparation; begin_email_send fences any later preference change.
    const walletSettings = result.data.wallet;
    const walletFingerprint = walletSettings.fingerprint;
    const lang = row.data?.lang ?? occasion.locale ?? "cs";
    let walletHtml = "";
    try {
      walletHtml = await prepareWalletEmail(
        { ...row, data: { ...row.data, lang } },
        delivery.tickets,
        walletSettings.feature,
        emailRpc,
      );
    } catch {
      console.warn("ticket_wallet_email_unavailable");
    }
    const method = result.data.payment_info?.payment_method;
    const payment = ticketEmailSubstitutions(
      result.data,
      lang,
      paymentRegistry.has(method)
        ? paymentRegistry.resolve(method).connector.displayName
        : String(method ?? ""),
    );
    const overviewContext = await orderEmailOverviewContext(row, emailRpc);
    const overviewUrl = overviewContext?.url ?? null;
    const overviewActions = overviewContext?.allowedActions ?? [];
    return {
      prepared: await prepareOrganizerOrderSender(await renderEmail({
        to: row.recipient,
        templateCode: row.code,
        requiredLinks: overviewRequiredLinks(overviewUrl, lang, overviewActions),
        context: {
          organization: row.organization,
          occasion: row.occasion,
          unit: row.unit,
        },
        substitutions: {
          ...payment,
          ...overviewEmailSubstitutions(overviewUrl, lang, overviewActions),
        },
        from: `${occasion.title} | Festapp <${Deno.env.get("DEFAULT_EMAIL")}>`,
        replyTo: reply_to,
        attachments: delivery.attachments,
        ticketBlock: delivery.html + walletHtml,
      }), row, emailRpc),
      postAction: {
        ...((overviewUrl || walletHtml) ? { tracking_policy: "disabled" } : {}),
        wallet_fingerprint: walletFingerprint,
        ticket_ids: delivery.tickets.map((t: any) => t.id),
      },
    };
  }
  const handlers: Record<string, any> = {
    order_confirmation: getTicketOrderConfirmationTemplate,
    order_reminder: getTicketOrderReminderTemplate,
    order_payment_notice: getTicketOrderPaidTemplate,
    order_update: getTicketOrderUpdateTemplate,
    order_storno: getTicketOrderStornoTemplate,
  };
  const handler = handlers[row.message_kind];
  if (!handler) throw new Error("email_renderer_missing");
  const secret = await emailRpc("generate_request_secret", {
    p_ttl_seconds: 120,
  });
  const rendered = await handler({
    ...row,
    data: { ...row.data, orderId: row.order_id, requestSecret: secret },
  }, null);
  // Server context and snapshotted recipient are authoritative, never live replacement recipient.
  const overviewContext = await orderEmailOverviewContext(row, emailRpc);
    const overviewUrl = overviewContext?.url ?? null;
    const overviewActions = overviewContext?.allowedActions ?? [];
  let formData = rendered.formData;
  if (row.message_kind !== "order_confirmation") {
    const current = await emailRpc("get_order_details_for_email", {
      p_order_id: row.order_id,
    });
    formData = current.data?.form_data;
    // A confirmed cancellation has its own instructions, independent of the original checkout.
    const payment = row.message_kind === "order_storno" && row.data?.cancellationSettlement
      ? null : current.data?.payment_info;
    if (payment) {
      rendered.subs.paymentMethodName =
        paymentRegistry.has(payment.payment_method)
          ? paymentRegistry.resolve(payment.payment_method).connector
            .displayName
          : String(payment.payment_method ?? "");
      rendered.subs.paymentAction = payment.payment_method === "bank" &&
          payment.collectionAction?.allowed === true
        ? rendered.subs.paymentDetails || rendered.subs.balanceReasoning || ""
        : "";
    }
    if (payment && paymentRegistry.hasHosted(payment.payment_method)) {
      const name =
        paymentRegistry.resolve(payment.payment_method).connector.displayName;
      Object.assign(
        rendered.subs,
        providerPaymentSubstitutions(
          payment,
          name,
          row.data?.lang ?? "cs",
          overviewEmailSubstitutions(overviewUrl, row.data?.lang, overviewActions)
            .order_overview_button,
        ),
      );
    }
  }

  const prepared = await renderOrderEmail(row, rendered, formData, overviewUrl, overviewActions, row.data?.lang);
  return {
    prepared: await prepareOrganizerOrderSender(prepared, row, emailRpc),
    postAction: {
      tracking_policy: overviewUrl ? "disabled" : safeClickTracking(
          prepared.html,
          (Deno.env.get("EMAIL_SAFE_CLICK_ORIGINS") ?? "").split(",").filter(
            Boolean,
          ),
        )
        ? "engagement"
        : "open",
      ...(rendered.context.orderHistoryId
        ? { history_id: rendered.context.orderHistoryId }
        : {}),
      ...(rendered.context.paymentInfoId
        ? { payment_info_id: rendered.context.paymentInfoId }
        : {}),
    },
  };
}
