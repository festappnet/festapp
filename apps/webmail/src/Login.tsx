import { MailSelect } from './MailSelect';
import { positiveId } from './newsletterApi';
import { dialogBackdrop } from './dialogBackdrop';
import { MailError, useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { LanguagePicker } from './LanguagePicker';
import { useEffect, useRef, useState, type FormEvent } from 'react';
import { namespacedEmail, type Connection } from './api';
import { offersPasskey, passkeyAssertion, signInWithPasskey } from './passkey';
import { GoogleSignIn, clearGoogleCallback, offersGoogle, startGoogle, type GoogleCallback, type GoogleStep } from './googleSignIn';
import { MailBrandLabel } from './brand';
import { exactAppOrigin, recoveryUrl } from './festappSession';

function RecoverPasskey({ connection, organization, lostKey = false }: {
  connection: Connection; organization: number; lostKey?: boolean;
}) {
  const [available, setAvailable] = useState<number | null>();
  const tenant = connection.organizations.find(({ id }) => id === organization);
  const origin = tenant?.appOrigin && exactAppOrigin(tenant.appOrigin);
  useEffect(() => {
    let live = true;
    setAvailable(undefined);
    if (!origin) return;
    void connection.client.rpc('passkey_recovery_origin_v1', { p_organization: organization })
      .then(({ data, error }) => { if (live) setAvailable(!error && data === origin ? organization : null); },
        () => { if (live) setAvailable(null); });
    return () => { live = false; };
  }, [connection, organization, origin]);
  if (!origin || available === null) return lostKey ? <p>{m.passkeyRecoverySupport()}</p> : null;
  return available === organization
    ? <a href={new URL('/login#recover-key', origin).href} target="_blank" rel="noopener noreferrer">{lostKey ? m.recoverLostPasskey() : m.recoverKey()}</a>
    : null;
}

export function Login({ connection, callback }: { connection: Connection; callback: GoogleCallback | null }) {
  const dedicatedOrganization = connection.tenant;
  const [organizationId, setOrganizationId] = useState(dedicatedOrganization?.id ??
    connection.organizations.find(({ id }) => id === (
      callback?.organization ?? (new URLSearchParams(location.search).get('view') === 'newsletters'
        ? positiveId(new URLSearchParams(location.search).get('organization')) : undefined)
    ))?.id ?? connection.organizations[0]?.id ?? 0);
  const recover = dedicatedOrganization?.id === organizationId
    ? recoveryUrl(dedicatedOrganization)
    : null;
  const dialog = useRef<HTMLDialogElement>(null);
  const emailField = useRef<HTMLInputElement>(null);
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [error, setError, reportError] = useNotice();
  const [busy, setBusy] = useState(Boolean(callback));
  const [code, setCode] = useState('');
  const [google, setGoogle] = useState<GoogleSignIn>();
  const [googleStep, setGoogleStep] = useState<GoogleStep>();
  const proofRequest = useRef<AbortController | null>(null);
  const startedCallback = useRef(false);

  const [canGoogle, setCanGoogle] = useState(false);
  const [canPasskey, setCanPasskey] = useState(false);
  useEffect(() => {
    let live = true;
    setCanPasskey(false);
    setCanGoogle(false);
    void offersGoogle(connection, organizationId).then((available) => { if (live) setCanGoogle(available); });
    void offersPasskey(connection, organizationId).then((available) => { if (live) setCanPasskey(available); });
    return () => { live = false; };
  }, [connection, organizationId]);

  useEffect(() => {
    dialog.current?.showModal();
    emailField.current?.focus();
    return () => proofRequest.current?.abort();
  }, []);

  useEffect(() => {
    if (!callback || startedCallback.current) return;
    startedCallback.current = true;
    clearGoogleCallback();
    if (!callback.pending || !callback.code || callback.organization !== organizationId) {
      setError(callback.cancelled ? m.googleCancelled : m.googleFailed);
      setBusy(false);
      return;
    }
    const flow = new GoogleSignIn(connection, callback.pending);
    const attempt = new AbortController();
    proofRequest.current = attempt;
    setGoogle(flow);
    void flow.claim(callback.code, attempt.signal).then((step) => {
      if (attempt.signal.aborted || !step) return;
      clearGoogleCallback();
      if (step.status === 'needs_account_proof') setEmail(step.email);
      setGoogleStep(step);
    }).catch((reason) => { if (!attempt.signal.aborted) reportError(reason); })
      .finally(() => { if (!attempt.signal.aborted) setBusy(false); });
  }, [callback, connection, organizationId]);

  function stopGoogle() {
    proofRequest.current?.abort();
    setGoogle(undefined);
    setGoogleStep(undefined);
    setPassword('');
    setCode('');
    setError();
    setBusy(false);
  }

  async function googleLogin() {
    setError();
    setBusy(true);
    try { await startGoogle(connection, organizationId); }
    catch (reason) { reportError(reason); setBusy(false); }
  }

  async function completeGoogle(event: FormEvent) {
    event.preventDefault();
    if (!google || !googleStep || busy) return;
    const controller = new AbortController();
    proofRequest.current = controller;
    setError();
    setBusy(true);
    try {
      const proof = googleStep.status === 'needs_account_proof'
        ? { operation: 'prove_existing' as const, email, password, supportsWebAuthn: Boolean(window.PublicKeyCredential && navigator.credentials?.get) }
        : googleStep.webAuthnOptions
          ? { operation: 'mfa_verify' as const, mfaAssertion: await passkeyAssertion(googleStep.webAuthnOptions, controller.signal) }
          : { operation: 'mfa_verify' as const, mfaCode: code };
      setPassword('');
      setCode('');
      const next = await google.advance(proof, controller.signal);
      if (next) setGoogleStep(next);
    } catch (reason) {
      if (!controller.signal.aborted) reportError(reason);
    } finally { if (!controller.signal.aborted) setBusy(false); }
  }

  async function passkey() {
    setBusy(true);
    setError();
    try { await signInWithPasskey(connection, organizationId); }
    catch (reason) { reportError(reason); }
    finally { setBusy(false); }
  }

  async function submit(event: FormEvent) {
    event.preventDefault();
    const organization = dedicatedOrganization ?? connection.organizations.find(({ id }) => id === organizationId);
    if (!organization || busy) return;
    setError();
    setBusy(true);
    try {
      const auth = connection.client.auth;
      const result = await auth.signInWithPassword({ email: namespacedEmail(email, organization), password });
      if (result.error) throw new MailError(m.invalidCredentials);
    } catch (reason) { reportError(reason); }
    finally { setBusy(false); }
  }

  return <main className="login-wrap">
    <dialog {...dialogBackdrop} ref={dialog} className="login-dialog" aria-labelledby="webmail-login-title"
      onCancel={(event) => event.preventDefault()}>
      <form className="login-form" onSubmit={googleStep ? completeGoogle : submit} aria-busy={busy}>
        <div className="login-header">
          <MailBrandLabel />
        </div>
        <div className="login-title">
          <h1 id="webmail-login-title">{googleStep?.status === 'needs_mfa' ? m.verifySignIn() : m.signInTitle()}</h1>
          {dedicatedOrganization && <p>{dedicatedOrganization.name}</p>}
        </div>
        {connection.organizations.length ? <>
          {!googleStep && !dedicatedOrganization && <label>{m.organization()}<MailSelect label={m.organization()} disabled={busy} value={organizationId}
            onChange={(value) => setOrganizationId(Number(value))}
            options={connection.organizations.map((item) => ({ value: item.id, label: item.name }))} /></label>}
          {!googleStep && (canGoogle || canPasskey) && <div className="login-methods">
            {canGoogle && <button className="login-google" type="button" disabled={busy} onClick={() => void googleLogin()}>{m.googleSignIn()}</button>}
            {canPasskey && <button type="button" disabled={busy} onClick={() => void passkey()}>{m.passkey()}</button>}
            <span className="login-methods-title">{m.orUsePassword()}</span>
          </div>}
          {googleStep?.status === 'needs_account_proof' && <p>{m.googleProofPrompt()}</p>}
          {googleStep?.status === 'needs_mfa'
            ? !googleStep.webAuthnOptions && <label>{m.googleCode()}<input name="code" inputMode="numeric" autoComplete="one-time-code" value={code} onChange={(event) => setCode(event.target.value)} required pattern="[0-9]{6}" /></label>
            : <>
              <label>{m.email()}<input ref={emailField} name="email" type="email" autoComplete="username" value={email} onChange={(event) => setEmail(event.target.value)} required /></label>
              <label>{m.password()}<input name="password" type="password" autoComplete="current-password" value={password} onChange={(event) => setPassword(event.target.value)} required /></label>
            </>}
          {error && <p className="error" role="alert">{error}</p>}
          <button className="primary" disabled={busy}>{googleStep ? m.verify() : m.signIn()}</button>
          {!googleStep && (recover
            ? <a href={recover} target="_blank" rel="noopener noreferrer">{m.recoverKey()}</a>
            : <RecoverPasskey connection={connection} organization={organizationId} />)}
          {googleStep && <button className="quiet" type="button" onClick={stopGoogle}>{m.backToSignIn()}</button>}
        </> : <p>{m.setupRequired()}</p>}
        <div className="login-language"><LanguagePicker /></div>
      </form>
    </dialog>
  </main>;
}

export function Verification({ connection, signOut }: { connection: Connection; signOut: () => void }) {
  const [code, setCode] = useState('');
  const [error, setError, reportError] = useNotice();
  const [busy, setBusy] = useState(false);
  async function submit(event: FormEvent) {
    event.preventDefault();
    setBusy(true);
    setError();
    try {
      const factors = await connection.client.auth.mfa.listFactors();
      const factor = factors.data?.totp.find((item) => item.status === 'verified');
      if (!factor) throw new MailError(m.factorUnavailable);
      const result = await connection.client.auth.mfa.challengeAndVerify({ factorId: factor.id, code });
      if (result.error) throw new MailError(m.invalidCode);
    } catch (reason) { reportError(reason); }
    finally { setBusy(false); }
  }
  return <main className="login-wrap"><form className="panel login" onSubmit={submit}>
    <LanguagePicker /><MailBrandLabel /><h1>{m.verifySignIn()}</h1>
    <label>{m.verificationCode()}<input inputMode="numeric" autoComplete="one-time-code" value={code} onChange={(event) => setCode(event.target.value)} required pattern="[0-9]{6}" /></label>
    <div className="actions"><button className="primary" disabled={busy}>{m.verify()}</button><button type="button" onClick={signOut}>{m.signOut()}</button></div>
    {error && <p className="error" role="alert">{error}</p>}
  </form></main>;
}


export function PasskeyVerification({ connection, userId, email, signOut }: { connection: Connection; userId: string; email: string; signOut: () => void }) {
  const prefix = email.match(/^(\d+)\+/)?.[1];
  const defaultOrganization = connection.tenant?.id ??
    connection.organizations.find(({ id }) => String(id) === prefix)?.id ?? connection.organizations[0]?.id;
  const [error, setError, reportError] = useNotice();
  const [busy, setBusy] = useState(false);
  async function approve() {
    if (!defaultOrganization) return;
    setBusy(true);
    setError();
    try { await signInWithPasskey(connection, defaultOrganization, userId); }
    catch (reason) { reportError(reason); }
    finally { setBusy(false); }
  }
  return <main className="login-wrap"><div className="panel login"><LanguagePicker /><MailBrandLabel /><h1>{m.verifyPasskey()}</h1><p>{m.passkeyAccountRequired()}</p>
    {defaultOrganization && <RecoverPasskey connection={connection} organization={defaultOrganization} lostKey />}
    <div className="actions"><button className="primary" disabled={busy || !defaultOrganization} onClick={() => void approve()}>{m.passkey()}</button><button onClick={signOut}>{m.signOut()}</button></div>
    {error && <p className="error" role="alert">{error}</p>}
  </div></main>;
}

export function PasskeyEnrollment({ connection, email, signOut }: {
  connection: Connection; email: string; signOut: () => void;
}) {
  const tenant = connection.tenant ??
    connection.organizations.find(({ id }) => email.startsWith(`${id}+`));
  const origin = tenant?.appOrigin && exactAppOrigin(tenant.appOrigin);
  return <main className="login-wrap"><div className="panel login">
    <LanguagePicker /><MailBrandLabel /><h1>{m.passkeyEnrollmentTitle()}</h1>
    <p>{m.passkeyAccountRequired()}</p><p>{m.passkeyEnrollmentHint()}</p>
    <div className="actions">
      {origin && <a className="primary" href={new URL('/login', origin).href} target="_blank" rel="noopener noreferrer">{m.passkeyEnrollmentOpenApp()}</a>}
      <button onClick={signOut}>{m.signOut()}</button>
    </div>
  </div></main>;
}
