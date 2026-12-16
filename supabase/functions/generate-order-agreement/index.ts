import { formatDisplayNumber } from '../_shared/numberFormatting.ts';
import { documentLimits, boundDocumentInput, boundDocumentOutput } from '../_shared/documentLimits.ts';
import { fetchPublicBinary, fetchPublicImage } from '../fetch-http-data/safeFetch.ts';
import { PDFDocument, rgb, PageSizes, PDFFont } from "npm:pdf-lib";
import * as fontkit from "../_shared/vendor/fontkit/fontkit.mjs";
import { supabaseAdmin, createUserClient } from "../_shared/supabaseUtil.ts";
import { authorizeRequest, AuthError } from "../_shared/auth.ts";
import {
  aggregateMetaSurchargeSums,
  extractMetaSurcharge,
  MetaSurchargeAmount,
} from "../_shared/metaSurcharge.ts";
import { Buffer } from "node:buffer";
import { AgreementConfig, parseAgreementConfig } from "./agreementConfig.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

// --- HELPER FUNCTIONS ---
function findFieldDataByType(fields: any[], formFields: any, type: string): any {
  if (!fields || !formFields) return null;
  const fieldDefinition = Object.values(formFields).find((field: any) => field.type === type);
  if (!fieldDefinition) return null;

  const fieldId = (fieldDefinition as any).id.toString();
  const fieldData = fields.find(f => f && f[fieldId] !== undefined);
  return fieldData ? fieldData[fieldId] : null;
}

function formatDate(isoString: string | null): string {
    if (!isoString) return "";
    try {
        const date = new Date(isoString);
        if (isNaN(date.getTime())) return "";
        const day = String(date.getDate()).padStart(2, '0');
        const month = String(date.getMonth() + 1).padStart(2, '0');
        const year = date.getFullYear();
        return `${day}.${month}.${year}`;
    } catch (e) {
        return "";
    }
}

// --- PDF GENERATION LOGIC ---
async function generateAgreement(data: any, config: AgreementConfig, limits: ReturnType<typeof documentLimits>): Promise<Uint8Array> {
  const pdfDoc = await PDFDocument.create();
  pdfDoc.registerFontkit(fontkit);

  let page = pdfDoc.addPage(PageSizes.A4);
  const firstPage = page;
  const { width, height } = page.getSize();

  let font: PDFFont, boldFont: PDFFont;
  try {
    const {bytes:fontData} = await fetchPublicBinary(config.fontUrl,undefined,limits.assetBytes,
      ['font/ttf','font/otf','application/x-font-ttf','application/font-sfnt','application/octet-stream']);
    
    font = await pdfDoc.embedFont(new Uint8Array(fontData));
    boldFont = font; // Reusing regular font as bold as requested

  } catch (e) {
    console.error("CRITICAL: Custom font failed to load. PDF will likely have encoding errors.", e);
    throw new Error("Custom font loading failed. Cannot generate PDF.");
  }

  const {bytes:logoImageBytes} = await fetchPublicImage(config.logoUrl,undefined,limits.assetBytes);
  const logoImage = await pdfDoc.embedPng(logoImageBytes);


  const colorPrimaryBlue = rgb(0.10, 0.20, 0.32);
  const colorSecondaryBlue = rgb(0.22, 0.35, 0.48);
  const colorAccent = rgb(0.08, 0.36, 0.35);
  const colorWhite = rgb(1, 1, 1);
  const fieldFill = rgb(0.97, 0.98, 0.99);
  const headerFill = rgb(0.90, 0.94, 0.97);
  const fieldBorderColor = rgb(0.83, 0.88, 0.92);
  const colorSeparatorLine = rgb(0.77, 0.83, 0.89);
  const colorLabelText = rgb(0.28, 0.34, 0.41);
  const colorDataText = rgb(0.12, 0.17, 0.23);

  const margin = 40;
  let y = height - margin - 12;

  const lineThickness = 0.3;
  const fieldTextPadding = 4;
  const fieldHeight = 18;

  const smallFontSize = 7.5;
  const regularFontSize = 9;
  const dataFontSize = 9;
  const sectionTitleFontSize = 12;
  const mainTitleFontSize = 22;

  const spaceBetweenRows = 5;
  const spaceBetweenSections = 14;
  const spaceBelowSectionTitle = 8;
  const spaceBelowLabel = 1.5;

  function getTextBaselineInField(fieldTopY: number, fHeight: number, textFontSize: number): number {
    return fieldTopY - fHeight + (fHeight - textFontSize) / 2 + (textFontSize / 10) + 1;
  }

  function drawField(text: string, x: number, fieldTopY: number, fieldWidth: number, fHeight: number, align: 'left' | 'center' | 'right' = 'left', currentFont = font, fontSize = dataFontSize, textColor = colorDataText) {
    page.drawRectangle({
      x, y: fieldTopY - fHeight, width: fieldWidth, height: fHeight,
      color: fieldFill, borderColor: fieldBorderColor, borderWidth: lineThickness,
    });
    let textX = x + fieldTextPadding;
    const textWidthVal = currentFont.widthOfTextAtSize(text, fontSize);
    if (align === 'center') textX = x + (fieldWidth - textWidthVal) / 2;
    else if (align === 'right') textX = x + fieldWidth - textWidthVal - fieldTextPadding;
    const textY = getTextBaselineInField(fieldTopY, fHeight, fontSize);
    page.drawText(text, { x: textX, y: textY, font: currentFont, size: fontSize, color: textColor });
  }

  function drawLabel(text: string, x: number, labelBaselineY: number, currentFont = font, fontSize = smallFontSize, color = colorLabelText) {
    page.drawText(text, { x, y: labelBaselineY, font: currentFont, size: fontSize, color: color });
  }

  const headerHeight = 32;
  const headerY = y - headerHeight + 10;
  const headerPadding = 12;
  const headerRight = width - margin - headerPadding;
  page.drawRectangle({
    x: margin, y: headerY, width: width - 2 * margin, height: headerHeight,
    color: colorPrimaryBlue,
  });
  page.drawText("Smlouva o zájezdu", {
    x: margin + headerPadding, y: headerY + 9,
    font: boldFont, size: mainTitleFontSize, color: colorWhite,
  });
  const contractNumber = data.contractNumber || '';
  const contractLabel = contractNumber ? `Č. smlouvy ${contractNumber}` : "Č. smlouvy";
  const contractWidth = font.widthOfTextAtSize(contractLabel, regularFontSize);
  drawLabel(contractLabel, headerRight - contractWidth, headerY + 12, font, regularFontSize, colorWhite);

  if (!/^([1-9][ACEFGHIJKLMNPQRUVWXY]){5}$/.test(data.orderSymbol ?? '')) throw new Error('Order symbol unavailable');
  page.drawText(`Symbol objednávky: ${data.orderSymbol}`, {
    x: margin, y: 20, font, size: 9, color: colorLabelText,
  });

  y = headerY - 5;
  const orgSectionTopY = y;
  y -= regularFontSize;
  drawLabel("Pořadatel zájezdu:", margin, y, font, regularFontSize - 0.5, colorSecondaryBlue);
  y -= (spaceBelowLabel + regularFontSize + 2);

  const orgTextLineHeight = regularFontSize + 2;
  const orgDataX = margin;
  let orgTextCurrentY = y;

  page.drawText(data.organizer.name || '', { x: orgDataX, y: orgTextCurrentY, font: boldFont, size: regularFontSize, color: colorDataText });
  orgTextCurrentY -= orgTextLineHeight;
  page.drawText(`IČO: ${data.organizer.ico || ''}  DIČ: ${data.organizer.dic || ''}`, { x: orgDataX, y: orgTextCurrentY, font: font, size: smallFontSize + 0.5, color: colorDataText });
  orgTextCurrentY -= orgTextLineHeight;
  page.drawText(`Sídlo firmy: ${data.organizer.address || ''}`, { x: orgDataX, y: orgTextCurrentY, font: font, size: smallFontSize + 0.5, color: colorDataText });
  orgTextCurrentY -= orgTextLineHeight;
  page.drawText(`Email: ${data.organizer.email || ''}`, { x: orgDataX, y: orgTextCurrentY, font: font, size: smallFontSize + 0.5, color: colorDataText });
  orgTextCurrentY -= orgTextLineHeight;
  page.drawText(`Telefon: ${data.organizer.phone || ''}`, { x: orgDataX, y: orgTextCurrentY, font: font, size: smallFontSize + 0.5, color: colorDataText });
  orgTextCurrentY -= orgTextLineHeight;
  page.drawText(`Číslo účtu: ${data.organizer.account || ''}`, { x: orgDataX, y: orgTextCurrentY, font: font, size: smallFontSize + 0.5, color: colorDataText });

  const logoAreaWidth = 170;
  const logoAreaX = width - margin - logoAreaWidth;
  const logoDims = logoImage.scale(logoAreaWidth / logoImage.width * 0.90); // Made logo bigger
  page.drawImage(logoImage, {
      x: logoAreaX,
      y: orgSectionTopY - logoDims.height,
      width: logoDims.width,
      height: logoDims.height,
  });

  y = Math.min(orgTextCurrentY, orgSectionTopY - logoDims.height);
  y -= (spaceBetweenSections * 0.8);
  page.drawLine({ start: { x: margin, y: y }, end: { x: width - margin, y: y }, thickness: lineThickness, color: colorSeparatorLine });

  y -= spaceBetweenSections;
  y -= sectionTitleFontSize;
  page.drawText("Informace k zájezdu", { x: margin , y: y, font: boldFont, size: sectionTitleFontSize, color: colorPrimaryBlue });
  y -= spaceBelowSectionTitle;

  const contentWidth = width - 2 * margin;
  const gap = 8;
  const rightEdge = width - margin;

  let rowY = y;
  y -= smallFontSize; drawLabel("Termín zájezdu:", margin, y); drawLabel("Název zájezdu:", margin + contentWidth/2 + gap, y);
  y -= spaceBelowLabel; const fieldTopInfo1 = y;
  drawField(data.tourInfo.tourDate || '', margin, fieldTopInfo1, contentWidth/2 - gap, fieldHeight);
  drawField(data.tourInfo.tourName || '', margin + contentWidth/2 + gap, fieldTopInfo1, contentWidth/2 - gap, fieldHeight);
  rowY = fieldTopInfo1 - fieldHeight - spaceBetweenRows;

  y = rowY;
  y -= smallFontSize; drawLabel("Doprava:", margin, y); drawLabel("Místo pobytu:", margin + contentWidth/2 + gap, y);
  y -= spaceBelowLabel; const fieldTopInfo2 = y;
  drawField(data.tourInfo.transport || '', margin, fieldTopInfo2, contentWidth/2 - gap, fieldHeight);
  drawField(data.tourInfo.placeOfStay || '', margin + contentWidth/2 + gap, fieldTopInfo2, contentWidth/2 - gap, fieldHeight);
  rowY = fieldTopInfo2 - fieldHeight - spaceBetweenRows;

  y = rowY;
  y -= smallFontSize; drawLabel("Nástupní místo:", margin, y); drawLabel("Počet dní:", margin + contentWidth/2 + gap, y);
  y -= spaceBelowLabel; const fieldTopInfo3 = y;
  drawField(data.tourInfo.departurePoint || '', margin, fieldTopInfo3, contentWidth/2 - gap, fieldHeight);
  drawField(data.tourInfo.nights || '', margin + contentWidth/2 + gap, fieldTopInfo3, contentWidth/2 - gap, fieldHeight);
  y = fieldTopInfo3 - fieldHeight - spaceBetweenRows;

  y -= spaceBetweenSections;
  y -= sectionTitleFontSize;
  page.drawText("Zákazník (objednatel)", { x: margin , y: y, font: boldFont, size: sectionTitleFontSize, color: colorPrimaryBlue });
  y -= spaceBelowSectionTitle;

  // --- START: RIGHT-ALIGNED CUSTOMER FIELDS ---
  const dobFieldWidth = 140;
  const dobFieldX = rightEdge - dobFieldWidth;
  const nameFieldWidth = dobFieldX - margin - gap;
  rowY = y;
  y -= smallFontSize; drawLabel("Příjmení, jméno:", margin, y); drawLabel("Datum nar.:", dobFieldX, y);
  y -= spaceBelowLabel; const clientFieldTop1 = y;
  drawField(data.client.fullName || '', margin, clientFieldTop1, nameFieldWidth, fieldHeight);
  drawField(data.client.dob || '', dobFieldX, clientFieldTop1, dobFieldWidth, fieldHeight);
  rowY = clientFieldTop1 - fieldHeight - spaceBetweenRows;

  y = rowY;
  y -= smallFontSize; drawLabel("Adresa včetně PSČ:", margin, y);
  y -= spaceBelowLabel; const clientFieldTop2 = y;
  drawField(data.client.address || '', margin, clientFieldTop2, contentWidth, fieldHeight);
  rowY = clientFieldTop2 - fieldHeight - spaceBetweenRows;

  // New Single Row: Nationality | Phone | Email
  // Ratios: ~20% | ~30% | ~50%
  const widthNat = (contentWidth - 2 * gap) * 0.20;
  const widthPhone = (contentWidth - 2 * gap) * 0.30;
  const widthEmail = (contentWidth - 2 * gap) * 0.50;

  y = rowY;
  y -= smallFontSize; 
  drawLabel("Státní příslušnost:", margin, y); 
  drawLabel("Tel. číslo:", margin + widthNat + gap, y); 
  drawLabel("Email:", margin + widthNat + gap + widthPhone + gap, y);

  y -= spaceBelowLabel; const clientFieldTop3 = y;
  
  drawField(data.client.nationality || '', margin, clientFieldTop3, widthNat, fieldHeight);
  drawField(data.client.phone || '', margin + widthNat + gap, clientFieldTop3, widthPhone, fieldHeight);
  drawField(data.client.email || '', margin + widthNat + gap + widthPhone + gap, clientFieldTop3, widthEmail, fieldHeight);
  
  y = clientFieldTop3 - fieldHeight - spaceBetweenRows;
  // --- END: RIGHT-ALIGNED CUSTOMER FIELDS ---

  y -= spaceBetweenSections;
  y -= sectionTitleFontSize;
  page.drawText("Cena a platba", { x: margin, y: y, font: boldFont, size: sectionTitleFontSize, color: colorPrimaryBlue });
  y -= spaceBelowSectionTitle;

  const calculationTableWidth = contentWidth * 0.62;
  const colDescW = calculationTableWidth * 0.45;
  const colPrice1W = calculationTableWidth * 0.22;
  const colNumPersW = calculationTableWidth * 0.11;
  const colTotalItemW = calculationTableWidth * 0.22;

  let leftY = y;

  const tableHeaderHeight = smallFontSize + spaceBelowLabel + 4;
  const colPriceX = margin + colDescW;
  const colCountX = colPriceX + colPrice1W;
  const colTotalX = colCountX + colNumPersW;
  const columnEdges = [margin, colPriceX, colCountX, colTotalX, margin + calculationTableWidth];
  const signatureLineY = margin + 30;
  const termsLineHeight = smallFontSize + 2.5;
  const termsLines = wrapText(data.termsClause || '', font, smallFontSize, contentWidth - 10);
  const termsBlockTopY = signatureLineY + 15 + termsLines.length * termsLineHeight;
  const paymentClauseLines = wrapText(data.paymentClause || '', font, smallFontSize, contentWidth);
  const bodyBottom = termsBlockTopY + 24 + paymentClauseLines.length * (smallFontSize + 2);

  function drawCalculationHeader(top: number) {
    const baseline = top - smallFontSize - 1;
    page.drawRectangle({
      x: margin, y: top - tableHeaderHeight, width: calculationTableWidth,
      height: tableHeaderHeight, color: headerFill,
    });
    drawLabel("Položka", margin + fieldTextPadding, baseline);
    drawLabel("Za osobu", colPriceX + fieldTextPadding, baseline);
    drawLabel("Osob", colCountX + fieldTextPadding, baseline);
    drawLabel(data.calculation.discount ? "Před slevou" : "Cena", colTotalX + fieldTextPadding, baseline);
    return top - tableHeaderHeight;
  }

  function drawCalculationRow(
    top: number, rowHeight: number, labels: string[], amount: string, count: string,
    fontSize: number, surcharge = false,
  ) {
    const color = surcharge ? colorPrimaryBlue : colorDataText;
    for (let i = 0; i < columnEdges.length - 1; i++) {
      page.drawRectangle({
        x: columnEdges[i], y: top - rowHeight, width: columnEdges[i + 1] - columnEdges[i],
        height: rowHeight, color: surcharge ? fieldFill : undefined,
        borderColor: fieldBorderColor, borderWidth: lineThickness,
      });
    }
    const labelLineHeight = fontSize + 2;
    labels.forEach((line, index) => {
      const rowCenter = getTextBaselineInField(top, rowHeight, fontSize);
      const baseline = rowCenter + ((labels.length - 1) / 2 - index) * labelLineHeight;
      drawLabel(line, margin + fieldTextPadding, baseline, font, fontSize, color);
    });
    const moneyWidth = font.widthOfTextAtSize(amount, fontSize);
    const moneySize = moneyWidth > 0
      ? Math.min(fontSize, fontSize * (colPrice1W - 2 * fieldTextPadding) / moneyWidth)
      : fontSize;
    const valueWidth = font.widthOfTextAtSize(amount, moneySize);
    const baseline = getTextBaselineInField(top, rowHeight, moneySize);
    for (const right of [colCountX, margin + calculationTableWidth]) {
      drawLabel(amount, right - fieldTextPadding - valueWidth, baseline, font, moneySize, color);
    }
    if (count) {
      const countX = colCountX + (colNumPersW - font.widthOfTextAtSize(count, fontSize)) / 2;
      drawLabel(count, countX, getTextBaselineInField(top, rowHeight, fontSize), font, fontSize, color);
    }
  }

  leftY = drawCalculationHeader(leftY);
  const itemLabelWidth = colDescW - 2 * fieldTextPadding;
  for (const item of data.calculation.items) {
    const priceText = `${formatDisplayNumber(item.pricePerPerson ?? 0, 'cs-CZ')} ${item.currency || 'Kč'}`;
    const itemLines = wrapCellLabel(item.description || '', font, dataFontSize, itemLabelWidth);
    const itemHeight = fieldHeight + Math.max(0, itemLines.length - 1) * (dataFontSize + 2);
    const surchargeLines = item.metaSurcharge
      ? wrapCellLabel(data.calculation.metaSurchargeLabel, font, smallFontSize, itemLabelWidth)
      : [];
    const surchargeHeight = surchargeLines.length
      ? fieldHeight + (surchargeLines.length - 1) * (smallFontSize + 2)
      : 0;

    if (leftY - itemHeight - surchargeHeight < bodyBottom) {
      if (pdfDoc.getPageCount() >= limits.pages || height - margin - 22 - tableHeaderHeight -
          itemHeight - surchargeHeight < bodyBottom) {
        throw new AuthError('Document output too large', 429);
      }
      page = pdfDoc.addPage(PageSizes.A4);
      drawLabel("Cena a platba (pokračování)", margin, height - margin, boldFont, sectionTitleFontSize, colorPrimaryBlue);
      leftY = drawCalculationHeader(height - margin - 16);
    }

    drawCalculationRow(leftY, itemHeight, itemLines, priceText, '1', dataFontSize);
    leftY -= itemHeight;
    if (surchargeHeight) {
      drawCalculationRow(leftY, surchargeHeight, surchargeLines, item.metaSurcharge, '', smallFontSize, true);
      leftY -= surchargeHeight;
    }
  }
  const calculationLastPage = page;
  page = firstPage;

  const paymentColumnGap = 34;
  const paymentPadding = 10;
  const paymentBlockX = margin + calculationTableWidth + paymentColumnGap;
  const paymentBlockWidth = rightEdge - paymentBlockX;
  const paymentContentX = paymentBlockX + paymentPadding;
  const paymentContentRight = rightEdge - paymentPadding;
  const paymentContentWidth = paymentContentRight - paymentContentX;
  let rightY = y;

  page.drawRectangle({
    x: paymentBlockX, y: rightY - tableHeaderHeight, width: paymentBlockWidth,
    height: tableHeaderHeight, color: headerFill,
  });
  drawLabel("Platba", paymentContentX, y - smallFontSize - 1);
  rightY -= tableHeaderHeight + 13;

  const paymentLineHeight = regularFontSize + 4;
  const isDeposit = data.calculation.isDepositPayment || false;
  const paymentSections = isDeposit
    ? [
      { label: "Záloha:", ...data.calculation.zaloha },
      { label: "Doplatek:", ...data.calculation.doplatek },
    ]
    : [{
      label: "Úhrada:",
      uhraditDo: data.calculation.zaloha.uhraditDo,
      castka: data.calculation.discount ? null : data.calculation.zaloha.castka,
    }];

  function drawPaymentValue(text: string, baseline: number, size = regularFontSize, color = colorDataText) {
    const textWidth = font.widthOfTextAtSize(text, size);
    page.drawText(text, { x: paymentContentRight - textWidth, y: baseline, font, size, color });
  }

  for (const section of paymentSections) {
    drawLabel(section.label, paymentContentX, rightY, boldFont, regularFontSize, colorDataText);
    rightY -= paymentLineHeight;
    if (section.castka != null) {
      drawLabel("Částka:", paymentContentX, rightY);
      drawPaymentValue(section.castka, rightY);
      rightY -= paymentLineHeight;
    }
    drawLabel("Uhradit do:", paymentContentX, rightY);
    drawPaymentValue(section.uhraditDo || '', rightY);
    rightY -= 9;
    page.drawLine({
      start: { x: paymentContentX, y: rightY },
      end: { x: paymentContentRight, y: rightY },
      thickness: lineThickness, color: colorSeparatorLine,
    });
    rightY -= paymentLineHeight + 3;
  }

  const discount = data.calculation.discount;
  if (discount) {
    drawLabel("Cena před slevou", paymentContentX, rightY, font, regularFontSize);
    drawPaymentValue(discount.originalPrice, rightY);
    rightY -= paymentLineHeight;

    const discountLabelWidth = paymentContentWidth - font.widthOfTextAtSize(discount.amount, regularFontSize) - fieldTextPadding;
    drawPaymentValue(discount.amount, rightY, regularFontSize, colorAccent);
    for (const line of wrapText(discount.label, font, regularFontSize, discountLabelWidth)) {
      drawLabel(line, paymentContentX, rightY, font, regularFontSize, colorAccent);
      rightY -= paymentLineHeight;
    }
  }

  rightY -= 8;
  const surchargeTotals: string[] = data.calculation.metaSurchargeTotals;
  const totalLabel = surchargeTotals.length
    ? data.calculation.paymentMethod === 'bank' ? "Celkem převodem" : "Celkem k úhradě"
    : discount ? "Celkem po slevě" : "Celkem";
  const totalRowHeight = 25;
  const totalBlockTop = rightY + 17;
  const summaryRows = surchargeTotals.map((amount) => {
    const amountWidth = font.widthOfTextAtSize(amount, regularFontSize + 3);
    const labelWidth = Math.max(36, paymentContentWidth - amountWidth - fieldTextPadding);
    const labels = wrapCellLabel(data.calculation.metaSurchargeLabel, font, regularFontSize, labelWidth);
    return { amount, labels, height: totalRowHeight + Math.max(0, labels.length - 1) * paymentLineHeight };
  });

  page.drawRectangle({
    x: paymentBlockX, y: totalBlockTop - totalRowHeight, width: paymentBlockWidth,
    height: totalRowHeight, color: colorPrimaryBlue,
  });
  drawLabel(totalLabel, paymentContentX, rightY, font, regularFontSize, colorWhite);
  drawPaymentValue(data.calculation.totalPriceForDisplay || '', rightY, regularFontSize + 3, colorWhite);
  rightY = totalBlockTop - totalRowHeight;

  let paymentLastPage = firstPage;
  for (const row of summaryRows) {
    if (rightY - row.height < bodyBottom) {
      if (pdfDoc.getPageCount() >= limits.pages || height - margin - row.height < bodyBottom) {
        throw new AuthError('Document output too large', 429);
      }
      page = pdfDoc.addPage(PageSizes.A4);
      paymentLastPage = page;
      rightY = height - margin;
    }
    page.drawRectangle({
      x: paymentBlockX, y: rightY - row.height, width: paymentBlockWidth,
      height: row.height, color: colorPrimaryBlue,
    });
    page.drawLine({
      start: { x: paymentContentX, y: rightY },
      end: { x: paymentContentRight, y: rightY },
      thickness: lineThickness, color: colorSeparatorLine,
    });
    row.labels.forEach((label, index) => {
      drawLabel(label, paymentContentX, rightY - 17 - index * paymentLineHeight, font, regularFontSize, colorWhite);
    });
    drawPaymentValue(row.amount, rightY - 17, regularFontSize + 3, colorWhite);
    rightY -= row.height;
  }

  page = paymentLastPage === firstPage ? calculationLastPage : paymentLastPage;
  y = (calculationLastPage === paymentLastPage
    ? Math.min(leftY, rightY)
    : page === paymentLastPage ? rightY : leftY) - 20;

  paymentClauseLines.forEach(line => {
    const textWidth = font.widthOfTextAtSize(line, smallFontSize);
    page.drawText(line, { x: margin + (contentWidth - textWidth)/2, y: y, font: font, size: smallFontSize, color: colorLabelText});
    y -= (smallFontSize + 2);
  });

  const signatureLineWidth = (contentWidth - gap) / 2;
  const signatureLabelBaselineY = signatureLineY - smallFontSize - 3;

  termsLines.forEach((line, index) => {
    page.drawText(line, {
      x: margin + 5, y: termsBlockTopY - index * termsLineHeight, font, size: smallFontSize, color: colorDataText,
    });
  });

  const podpisZakaznikaLabelText = "Podpis zákazníka";
  page.drawLine({ start: {x: margin, y: signatureLineY}, end: {x: margin + signatureLineWidth, y: signatureLineY}, thickness: lineThickness, color: colorSecondaryBlue });
  drawLabel(podpisZakaznikaLabelText, margin + (signatureLineWidth - font.widthOfTextAtSize(podpisZakaznikaLabelText,smallFontSize))/2 , signatureLabelBaselineY, font, smallFontSize, colorSecondaryBlue);

  const dateLabelText = "Datum";
  const dateText = data.signatureDate || '';
  const dateFieldX = rightEdge - signatureLineWidth;
  page.drawLine({ start: {x: dateFieldX, y: signatureLineY}, end: {x: rightEdge, y: signatureLineY}, thickness: lineThickness, color: colorSecondaryBlue });
  page.drawText(dateText, {
      x: dateFieldX + (signatureLineWidth - font.widthOfTextAtSize(dateText, regularFontSize)) / 2,
      y: signatureLineY + 5,
      font: font,
      size: regularFontSize,
      color: colorDataText,
  });
  drawLabel(dateLabelText, dateFieldX + (signatureLineWidth - font.widthOfTextAtSize(dateLabelText,smallFontSize))/2, signatureLabelBaselineY, font, smallFontSize, colorSecondaryBlue);

  const bytes=await pdfDoc.save();
  boundDocumentOutput(bytes,pdfDoc.getPageCount(),limits);
  return bytes;
}

function wrapText(text: string, currentFont: PDFFont, fontSize: number, maxWidth: number): string[] {
  if (!text) return [];
  const words = text.split(' ');
  const lines: string[] = [];
  if (words.length === 0 || !words[0]) return [""];
  let currentLine = words[0];

  for (let i = 1; i < words.length; i++) {
    const word = words[i];
    if (!word) continue;
    const testLine = currentLine + " " + word;
    try {
        if (currentFont.widthOfTextAtSize(testLine, fontSize) < maxWidth) {
            currentLine = testLine;
        } else {
            lines.push(currentLine);
            currentLine = word;
        }
    } catch (e) {
        console.warn("Warning: Error during text wrapping width calculation.", e);
        if (currentLine.length > word.length || lines.length === 0 ) lines.push(currentLine);
        currentLine = word;
    }
  }
  lines.push(currentLine);
  return lines;
}

function wrapCellLabel(text: string, font: PDFFont, size: number, width: number): string[] {
  const cleanText = text.trim().replace(/\s+/g, ' ');
  const lines = wrapText(cleanText, font, size, width);
  const maxLines = 2;
  return lines.slice(0, maxLines).map((line, index) => {
    const truncated = font.widthOfTextAtSize(line, size) > width
      || (index === maxLines - 1 && lines.length > maxLines);
    if (!truncated) return line;
    const chars = Array.from(line);
    while (chars.length && font.widthOfTextAtSize(chars.join('').trimEnd() + '…', size) > width) {
      chars.pop();
    }
    return chars.join('').trimEnd() + '…';
  });
}

// --- MAIN DENO SERVER ---
Deno.serve(async (req: Request) => {
  try {
    if (req.method === "OPTIONS") {
      return new Response("ok", { headers: corsHeaders });
    }

    const body = await req.json();
    if (!body || typeof body !== "object" || Array.isArray(body) ||
        Object.keys(body).some((key) => !["requestSecret", "orderId"].includes(key))) {
      throw new Error("Invalid request body");
    }
    const { requestSecret, orderId } = body;

    if (!orderId) {
        throw new Error("Order ID is missing from the request");
    }

    const authorizationHeader = req.headers.get("Authorization");
    let client;
    if (requestSecret) { await authorizeRequest({ requestSecret }); client = supabaseAdmin; }
    else if (authorizationHeader) client = createUserClient(authorizationHeader);
    else throw new AuthError("Unauthorized",401);
    const { data: rpcData, error: rpcError } = await client.rpc('get_order_agreement_data_v1', { p_order: orderId });

    if (rpcError) {
      throw new AuthError("Order document temporarily unavailable",rpcError.code === "PT429" ? 429 : 403);
    }
    if (!rpcData || !rpcData.data) {
        throw new Error(`No data returned from RPC for orderId: ${orderId}`);
    }

    const limits=documentLimits(rpcData);
    boundDocumentInput(rpcData,limits.inputBytes);
    const { order: rpcOrder, occasion, form_fields, payment_info, agreement_discount } = rpcData.data;
    const features: unknown = occasion?.features;
    const contractFeature = Array.isArray(features)
        ? features.find((feature) => feature?.code === 'contract' && feature.is_enabled === true)
        : null;
    if (!contractFeature) throw new AuthError('Agreement feature is disabled', 403);


    const { data: externalServices, error: externalServicesError } =
      await supabaseAdmin.rpc("get_external_services", { p_order_id: orderId });
    if (externalServicesError) throw new Error("Agreement configuration unavailable");
    boundDocumentInput(externalServices,limits.inputBytes);
    const agreementConfig = parseAgreementConfig(externalServices);

    const orderFields = rpcOrder?.data?.fields;

    const surname = findFieldDataByType(orderFields, form_fields, 'surname') || '';
    const name = findFieldDataByType(orderFields, form_fields, 'name') || '';
    const clientData = {
        fullName: [surname, name].filter(Boolean).join(', ') || 'N/A',
        address: findFieldDataByType(orderFields, form_fields, 'address') || 'N/A',
        nationality: findFieldDataByType(orderFields, form_fields, 'nationality') || 'N/A',
        email: findFieldDataByType(orderFields, form_fields, 'email') || rpcOrder?.data?.email || 'N/A',
        phone: findFieldDataByType(orderFields, form_fields, 'phone') || rpcOrder?.data?.phone || 'N/A',
        dob: formatDate(findFieldDataByType(orderFields, form_fields, 'birth_date')),
    };

    const startTime = occasion?.start_time ? new Date(occasion.start_time) : null;
    const endTime = occasion?.end_time ? new Date(occasion.end_time) : null;
    let nights = 'N/A';
    if(startTime && endTime) {
        const diffTime = Math.abs(endTime.getTime() - startTime.getTime());
        const diffDays = Math.ceil(diffTime / (1000 * 60 * 60 * 24));
        nights = String(diffDays);
    }

    const occasionDescription = occasion?.description || '';
    const transportMatch = occasionDescription.match(/Doprava (.*?)\./);

    const tourInfoData = {
        tourDate: contractFeature.tour_date || `${formatDate(occasion?.start_time)} - ${formatDate(occasion?.end_time)}`,
        transport: contractFeature.transport || transportMatch?.[1] || "Bude upřesněno",
        departurePoint: contractFeature.departure_point || "Podle domluvy",
        notes: contractFeature.notes || "",
        tourName: contractFeature.tour_name || occasion?.title || 'N/A',
        placeOfStay: contractFeature.place_of_stay || "Medjugorje",
        nights: contractFeature.number_of_days || nights,
    };

    const depositFeatureRaw = occasion?.features?.find((f: any) => f.code === 'deposit');
    const depositFeature = depositFeatureRaw?.is_enabled ? depositFeatureRaw : null;
    const isVirtualMode = depositFeature?.deposit_mode === 'virtual';
    const configuredSurchargeLabel = depositFeature?.meta_surcharge_description;
    const metaSurchargeLabel = (typeof configuredSurchargeLabel === 'string' && configuredSurchargeLabel.trim())
        || 'Doplatek na místě';

    // Flatten products across ALL tickets in the order so multi-person contracts list every item.
    // Tickets are 1-indexed in the contract label (e.g. "Lístek 1: ...").
    const allTickets = rpcOrder?.data?.tickets || [];
    const multipleTickets = allTickets.length > 1;
    const flatProducts: any[] = allTickets.flatMap((t: any, idx: number) =>
        (t?.products || []).map((p: any) => ({ ...p, _ticketIndex: idx + 1 }))
    );

    // Per-product meta surcharge amounts collected during the items.map below.
    // Aggregate per currency for the payment summary.
    const metaSurchargeAmounts: MetaSurchargeAmount[] = [];
    // PDF uses raw 3-letter codes ("150 EUR") to match the organizer info section,
    // unlike the email which prefers Intl currency style ("150 €").
    const pdfFormatAmount = (abs: number, currency: string) =>
        `${formatDisplayNumber(abs, 'cs-CZ')} ${currency}`;

    const calculationItems = flatProducts.map((p: any) => {
        const title = p.title || '';
        const typeTitle = p.type_title || '';
        const ticketPrefix = multipleTickets ? `Lístek ${p._ticketIndex}: ` : '';
        const description = typeTitle
            ? `${ticketPrefix}${title} (${typeTitle})`
            : `${ticketPrefix}${title}`;
        const surcharge = extractMetaSurcharge(p, depositFeature?.deposit_mode);
        if (surcharge) metaSurchargeAmounts.push(surcharge);

        return {
            description,
            pricePerPerson: (agreement_discount ? p.base_price : p.price) ?? p.price ?? 0,
            currency: p.currency_code || 'Kč',
            metaSurcharge: surcharge ? pdfFormatAmount(surcharge.amount, surcharge.currency) : null,
        };
    });

    const orderAmount = Number(payment_info?.amount ?? (agreement_discount ? rpcOrder.price : 0));
    const depositAmount = payment_info?.deposit_amount != null ? Number(payment_info.deposit_amount) : 0;
    const orderCurrency = payment_info?.currency_code || rpcOrder?.currency_code || 'Kč';
    // In virtual mode the "doplatek" is purely visual (rendered as a sub-line under each
    // product via meta_surcharge); there is no payment-linked split. Suppress the
    // Záloha / Doplatek breakdown even if payment_info.deposit_amount is populated
    // (e.g. legacy orders created before the mode switch).
    const isDepositPayment = !isVirtualMode && depositAmount > 0 && depositAmount < orderAmount;
    const doplatekAmount = isDepositPayment ? orderAmount - depositAmount : 0;

    // Determine surcharge deadline from payment_info
    // deposit_deadline set = specific date, NULL with deposit = on-site payment
    let doplatekUhraditDo = '';
    if (isDepositPayment) {
        if (payment_info?.deposit_deadline) {
            doplatekUhraditDo = formatDate(payment_info.deposit_deadline);
        } else {
            doplatekUhraditDo = 'Na místě';
        }
    }

    const discountRate = agreement_discount?.basis_points != null
        ? ` (${formatDisplayNumber(agreement_discount.basis_points / 100, 'cs-CZ')} %)`
        : '';
    const discount = agreement_discount
        ? {
            label: `Slevový kód${discountRate}`,
            amount: `−${pdfFormatAmount(agreement_discount.amount, agreement_discount.currency)}`,
            originalPrice: pdfFormatAmount(orderAmount + Number(agreement_discount.amount), orderCurrency),
        }
        : null;
    const totalPriceDisplay = orderAmount > 0 || agreement_discount
        ? pdfFormatAmount(orderAmount, orderCurrency)
        : 'N/A';

    // Format per-currency meta surcharge sums for the PDF.
    const metaSurchargeTotals = aggregateMetaSurchargeSums(metaSurchargeAmounts).map(
        ({ currency, sum }) => pdfFormatAmount(sum, currency),
    );

    const calculationData = {
        items: calculationItems,
        zaloha: {
            castka: isDepositPayment
                ? `${formatDisplayNumber(depositAmount, 'cs-CZ')} ${orderCurrency}`
                : (orderAmount > 0 || agreement_discount ? totalPriceDisplay : 'Dle pokynů'),
            uhraditDo: formatDate(payment_info?.deadline),
        },
        doplatek: {
            totalAmount: doplatekAmount,
            castka: doplatekAmount > 0 ? `${formatDisplayNumber(doplatekAmount, 'cs-CZ')} ${orderCurrency}` : '',
            uhraditDo: doplatekUhraditDo || 'Dle pokynů',
        },
        isDepositPayment,
        discount,
        totalPriceForDisplay: totalPriceDisplay,
        paymentMethod: payment_info?.payment_method || rpcOrder.payment_method,
        metaSurchargeLabel,
        metaSurchargeTotals,
    };

    const dataForPdf = {
        orderSymbol: rpcOrder.order_symbol,
        contractNumber: payment_info?.variable_symbol?.toString() || '',
        organizer: agreementConfig.organizer,
        tourInfo: tourInfoData,
        client: clientData,
        calculation: calculationData,
        paymentClause: contractFeature.payment_info || agreementConfig.paymentClause,
        termsClause: agreementConfig.termsClause,
        signatureDate: '',
    };

    const pdfBytes = await generateAgreement(dataForPdf, agreementConfig, limits);
    const base64Pdf = Buffer.from(pdfBytes).toString('base64');
    
    if (!rpcOrder?.order_symbol) throw new Error('Order symbol unavailable');
    const filenameCode = rpcOrder.order_symbol;

    return new Response(
      JSON.stringify({ file: base64Pdf, filename: `contract_${filenameCode}.pdf` }),
      {
        headers: { ...corsHeaders, "Content-Type": "application/json" },
        status: 200,
      }
    );
  } catch (error: any) {
    const isAuthError = error instanceof AuthError;
    const status = isAuthError ? error.status : 500;
    const message = error.message || "Unknown error";
    
    if (!isAuthError) {
        console.error("Error generating agreement PDF:", error);
    }

    return new Response(
      JSON.stringify({ error: message }),
      {
        headers: { ...corsHeaders, "Content-Type": "application/json" },
        status: status,
      }
    );
  }
});
