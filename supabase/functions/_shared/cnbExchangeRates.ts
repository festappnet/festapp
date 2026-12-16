const api = "https://api.cnb.cz/cnbapi/exrates/daily";
const txt = "https://www.cnb.cz/cs/financni-trhy/devizovy-trh/kurzy-devizoveho-trhu/kurzy-devizoveho-trhu/denni_kurz.txt";

export const isFixingDate = (date: string): boolean => {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date)) return false;
  const time = Date.parse(date);
  return Number.isFinite(time) && new Date(time).toISOString().slice(0, 10) === date;
};

type Rates = Record<string, { amount: string; rate: string }>;

function readRates(rows: unknown, textual = false) {
  if (!Array.isArray(rows) || rows.length === 0 || rows.length > 100) {
    throw new Error("Invalid CNB rates");
  }
  const date = rows[0]?.validFor;
  if (typeof date !== "string" || !isFixingDate(date)) throw new Error("Invalid CNB date");
  const rates: Rates = { CZK: { amount: "1", rate: "1" } };
  for (const row of rows) {
    const rate = String(row?.rate);
    if (row?.validFor !== date || typeof row.currencyCode !== "string" ||
      !/^[A-Z]{3}$/.test(row.currencyCode) || rates[row.currencyCode] ||
      !Number.isSafeInteger(row.amount) || row.amount <= 0 ||
      typeof row.rate !== (textual ? "string" : "number") ||
      !/^\d+(\.\d{1,6})?$/.test(rate) || Number(rate) <= 0) {
      throw new Error("Invalid CNB rate");
    }
    rates[row.currencyCode] = { amount: String(row.amount), rate };
  }
  return { date, source: "CNB", base: "CZK", rates };
}

type Fixing = { date: string; source: "CNB_API" | "CNB_TXT"; units: number; rate: string };

async function fetchRates(url: string, fetcher: typeof fetch) {
  const response = await fetcher(url, { signal: AbortSignal.timeout(8000), redirect: "error" });
  if (!response.ok) throw new Error("Unavailable CNB rates");
  const text = await response.text();
  if (text.length > 64000) throw new Error("Invalid CNB response");
  return text;
}

export async function fetchCnbLatest(fetcher: typeof fetch, now: number) {
  const result = readRates(JSON.parse(await fetchRates(api, fetcher)).rates);
  const age = now - Date.parse(result.date);
  if (age > 7 * 86400000 || age < -86400000) throw new Error("Stale CNB rates");
  return result;
}

function readTxt(body: string) {
  const [stamp, header, ...lines] = body.trim().split(/\r?\n/);
  const match = /^(\d{2})\.(\d{2})\.(\d{4}) #\d+$/.exec(stamp);
  if (!match || header !== "země|měna|množství|kód|kurz") throw new Error("Invalid CNB TXT");
  const validFor = `${match[3]}-${match[2]}-${match[1]}`;
  return readRates(lines.map(line => {
    const fields = line.split("|");
    if (fields.length !== 5) throw new Error("Invalid CNB TXT row");
    return { validFor, amount: Number(fields[2]), currencyCode: fields[3], rate: fields[4].replace(",", ".") };
  }), true);
}

function easterSunday(year: number): number {
  const a = year % 19;
  const b = Math.floor(year / 100);
  const c = year % 100;
  const h = (19 * a + b - Math.floor(b / 4) - Math.floor((b - Math.floor((b + 8) / 25) + 1) / 3) + 15) % 30;
  const l = (32 + 2 * (b % 4) + 2 * Math.floor(c / 4) - h - c % 4) % 7;
  const m = Math.floor((a + 11 * h + 22 * l) / 451);
  const offset = h + l - 7 * m + 114;
  return Date.UTC(year, Math.floor(offset / 31) - 1, (offset % 31) + 1);
}

function isCnbBusinessDay(time: number) {
  const day = new Date(time);
  if ([0, 6].includes(day.getUTCDay())) return false;
  const fixed = ["01-01", "05-01", "05-08", "07-05", "07-06", "09-28", "10-28", "11-17", "12-24", "12-25", "12-26"];
  if (fixed.includes(day.toISOString().slice(5, 10))) return false;
  const year = day.getUTCFullYear();
  const relativeToEaster = (time - easterSunday(year)) / 86400000;
  return relativeToEaster !== 1 && (year < 2016 || relativeToEaster !== -2);
}

function verifyDated(
  result: ReturnType<typeof readRates>,
  requested: string,
  source: Fixing["source"],
  allowPrevious: boolean,
): Fixing & { publicationPending?: true } {
  const eur = result.rates.EUR;
  const fixing = Date.parse(result.date);
  const requestedTime = Date.parse(requested);
  if (!eur || fixing > requestedTime || requestedTime - fixing > 7 * 86400000 || !isCnbBusinessDay(fixing)) {
    throw new Error("CNB fixing does not cover the requested date");
  }
  // An older fixing covers intervening holidays. Only a request for today may
  // use the preceding business day's fixing while today's publication is pending.
  for (let day = fixing + 86400000; day < requestedTime; day += 86400000) {
    if (isCnbBusinessDay(day)) throw new Error("CNB fixing does not cover the requested date");
  }
  const value = { date: result.date, source, units: Number(eur.amount), rate: eur.rate };
  if (fixing < requestedTime && isCnbBusinessDay(requestedTime)) {
    if (!allowPrevious) throw new Error("CNB fixing does not cover the requested date");
    return { ...value, publicationPending: true };
  }
  return value;
}

export async function fetchCnbDated(
  requested: string,
  fetcher: typeof fetch = fetch,
  allowPrevious = false,
): Promise<Fixing & { publicationPending?: true }> {
  if (!isFixingDate(requested)) throw new Error("Invalid requested CNB date");
  let previous: (Fixing & { publicationPending?: true }) | undefined;
  try {
    const result = readRates(JSON.parse(await fetchRates(`${api}?date=${requested}`, fetcher)).rates);
    const fixing = verifyDated(result, requested, "CNB_API", allowPrevious);
    if (!fixing.publicationPending) return fixing;
    previous = fixing;
  } catch {
    // TXT is an independent official format for the same fixing.
  }
  const date = requested.split("-").reverse().join(".");
  try {
    const fixing = verifyDated(readTxt(await fetchRates(`${txt}?date=${date}`, fetcher)), requested, "CNB_TXT", allowPrevious);
    return fixing.publicationPending && previous ? previous : fixing;
  } catch (error) {
    if (previous) return previous;
    throw error;
  }
}
