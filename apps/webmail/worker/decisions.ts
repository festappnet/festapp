// Server-defined text decisions only. Neither instructions nor model come from the sender.
const model = 'clef-flash';
const contextLimit = 24576;
type Choice = { type: 'choice'; instructions: string; criteria: Record<string, string> };
type Request = { model: string; state: Record<string, string>; questions: { mail: Choice } };
export type DecisionsAi = {
  run(model: string, input: Request, options: { returnRawResponse: true }): Promise<Response>;
};
type Failure = 'allocation' | 'plan' | 'timeout' | 'rate_limit' | 'provider' | 'invalid';
type Receipt = {
  requestId: string; requestSource: 'client' | 'provider'; latencyMs: number;
  model?: string; tokens?: number; outputTokens?: number;
};
type Decision = { choice: string; probability: number; error?: never } | { error: Failure };
type Raw = {
  id?: string; model?: string; success?: boolean;
  usage?: { input_tokens?: number; output_tokens?: number };
  answers?: { mail?: { type: string; choice: string; confidence: number; probabilities: Record<string, number> } };
};

function providerFailure(value: unknown, status?: number): Failure {
  const err = value as { code?: unknown; errors?: { code?: unknown }[]; status?: number } | null;
  const code = err?.errors?.[0]?.code ?? err?.code;
  if (code === 3036 || code === '3036') return 'allocation';
  if (code === 5035 || code === '5035') return 'plan';
  return code === 3040 || code === '3040' || (status ?? err?.status) === 429 ? 'rate_limit' : 'provider';
}

// Read only a bounded JSON envelope. Never log response bodies or exception messages.
async function readEnvelope(response: Response) {
  const reader = response.body?.getReader();
  if (!reader) return null;
  const decoder = new TextDecoder();
  let total = 0, text = '';
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > 16384) {
      void reader.cancel().catch(() => undefined);
      return null;
    }
    text += decoder.decode(value, { stream: true });
  }
  try { return JSON.parse(text + decoder.decode()) as Raw & { result?: Raw }; }
  catch { return null; }
}

function validate(raw: Raw, question: Choice): Decision {
  const answer = raw.answers?.mail;
  const probabilities = answer?.probabilities;
  const keys = Object.keys(question.criteria);
  const unit = (n: number) => Number.isFinite(n) && n >= 0 && n <= 1;
  if (!raw.answers || Object.keys(raw.answers).length !== 1 || answer?.type !== 'choice'
    || !keys.includes(answer.choice) || !unit(answer.confidence) || !probabilities
    || Object.keys(probabilities).length !== keys.length
    || keys.some(k => !unit(probabilities[k]) || probabilities[k] > probabilities[answer.choice])
    || Math.abs(keys.reduce((sum, k) => sum + probabilities[k], 0) - 1) > 0.001) return { error: 'invalid' };
  return { choice: answer.choice, probability: probabilities[answer.choice] };
}

export async function decideText(ai: DecisionsAi, state: Request['state'], question: Choice, timeout: number) {
  const started = Date.now();
  const receipt: Receipt = { requestId: crypto.randomUUID(), requestSource: 'client', latencyMs: 0 };
  function correlate(id: unknown) {
    if (typeof id === 'string' && /^[a-zA-Z0-9._:-]{1,128}$/.test(id)) {
      receipt.requestId = id;
      receipt.requestSource = 'provider';
    }
  }
  async function read(): Promise<Decision> {
    const input = { model, state, questions: { mail: question } };
    if (new TextEncoder().encode(JSON.stringify(input)).length > 16000) return { error: 'invalid' };
    const response = await ai.run('@cf/cloudflare/clef-flash', input, { returnRawResponse: true });
    correlate(response.headers.get('cf-ai-request-id'));
    const envelope = await readEnvelope(response);
    if (!response.ok || envelope?.success === false) return { error: providerFailure(envelope, response.status) };
    const raw = envelope?.result ?? envelope;
    if (!raw || typeof raw !== 'object') return { error: 'invalid' };
    correlate(raw.id);
    // Keep metering even if a billed response fails answer validation.
    if (raw.model !== model && raw.model !== '@cf/cloudflare/clef-flash') return { error: 'invalid' };
    receipt.model = model;
    const tokens = raw.usage?.input_tokens;
    const output = raw.usage?.output_tokens;
    if (typeof tokens !== 'number' || !Number.isSafeInteger(tokens) || tokens < 1 || tokens > contextLimit) {
      return { error: 'invalid' };
    }
    receipt.tokens = tokens;
    if (output !== undefined) {
      if (!Number.isSafeInteger(output) || output < 0 || output > contextLimit) return { error: 'invalid' };
      receipt.outputTokens = output;
    }
    return validate(raw, question);
  }
  let timer: ReturnType<typeof setTimeout> | undefined;
  let result: Decision;
  try {
    result = await Promise.race([read(), new Promise<Decision>(resolve => {
      timer = setTimeout(() => resolve({ error: 'timeout' }), timeout);
    })]);
  } catch (error) {
    result = { error: providerFailure(error) };
  } finally {
    clearTimeout(timer);
  }
  return { ...receipt, latencyMs: Math.max(0, Date.now() - started), ...result };
}
