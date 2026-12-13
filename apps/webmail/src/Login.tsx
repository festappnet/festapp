import { MailError, useNotice } from './notice';
import { m } from './paraglide/messages.js';
import { LanguagePicker } from './LanguagePicker';
import { useEffect, useState, type FormEvent } from 'react';
import { namespacedEmail, type Connection } from './api';
import { offersPasskey, signInWithPasskey } from './passkey';
import { exactAppOrigin } from './festappSession';

export function Login({ connection }: { connection: Connection }) {
  const [organizationId, setOrganizationId] = useState(connection.organizations[0]?.id ?? 0);
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [error, setError, reportError] = useNotice();
  const [busy, setBusy] = useState(false);

  const [canPasskey, setCanPasskey] = useState(false);
  const dedicatedOrganization = connection.tenant;
  const appOrigin = dedicatedOrganization?.appOrigin;
  useEffect(() => {
    if (dedicatedOrganization) return;
    let live = true;
    setCanPasskey(false);
    void offersPasskey(connection, organizationId).then((available) => { if (live) setCanPasskey(available); });
    return () => { live = false; };
  }, [connection, organizationId, dedicatedOrganization]);

  async function passkey() {
    setBusy(true);
    setError();
    try { await signInWithPasskey(connection, organizationId); }
    catch (reason) { reportError(reason); }
    finally { setBusy(false); }
  }

  async function submit(event: FormEvent) {
    event.preventDefault();
    const organization = connection.organizations.find(({ id }) => id === organizationId);
    if (!organization) return;
    setError();
    setBusy(true);
    try {
      const auth = connection.client.auth;
      const result = await auth.signInWithPassword({ email: namespacedEmail(email, organization), password });
      if (result.error) throw new MailError(m.invalidCredentials);
    } catch (reason) { reportError(reason); }
    finally { setBusy(false); }
  }

  if (dedicatedOrganization) {
    const origin = appOrigin && exactAppOrigin(appOrigin);
    const login = origin ? new URL('/settings/connections?webmail=1', origin) : null;
    return <main className="login-wrap"><div className="panel login">
      <LanguagePicker /><div className="brand"><i aria-hidden>✉</i>{m.brand()}</div><h1>{m.signInTitle()}</h1>
      <p>{dedicatedOrganization.name}</p>
      {login ? <a className="login-action" href={login.href}>{m.continueWithFestapp()}</a> : <p>{m.setupRequired()}</p>}
    </div></main>;
  }

  return <main className="login-wrap"><form className="panel login" onSubmit={submit}>
    <LanguagePicker /><div className="brand"><i aria-hidden>✉</i>{m.brand()}</div><h1>{m.signInTitle()}</h1>
    {connection.organizations.length ? <>
      <label>{m.organization()}<select value={organizationId} onChange={(event) => setOrganizationId(Number(event.target.value))}>{connection.organizations.map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}</select></label>
      <label>{m.email()}<input type="email" autoComplete="email" value={email} onChange={(event) => setEmail(event.target.value)} required /></label>
      <label>{m.password()}<input type="password" autoComplete="current-password" value={password} onChange={(event) => setPassword(event.target.value)} required /></label>
      <button className="primary" disabled={busy}>{m.signIn()}</button>
      {canPasskey && <button type="button" disabled={busy} onClick={() => void passkey()}>{m.passkey()}</button>}
    </> : <p>{m.setupRequired()}</p>}
    {error && <p className="error" role="alert">{error}</p>}
  </form></main>;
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
    <LanguagePicker /><div className="brand"><i aria-hidden>✉</i>{m.brand()}</div><h1>{m.verifySignIn()}</h1>
    <label>{m.verificationCode()}<input inputMode="numeric" autoComplete="one-time-code" value={code} onChange={(event) => setCode(event.target.value)} required pattern="[0-9]{6}" /></label>
    <div className="actions"><button className="primary" disabled={busy}>{m.verify()}</button><button type="button" onClick={signOut}>{m.signOut()}</button></div>
    {error && <p className="error" role="alert">{error}</p>}
  </form></main>;
}


export function PasskeyVerification({ connection, userId, email, signOut }: { connection: Connection; userId: string; email: string; signOut: () => void }) {
  const prefix = email.match(/^(\d+)\+/)?.[1];
  const defaultOrganization = connection.organizations.find(({ id }) => String(id) === prefix)?.id ?? connection.organizations[0]?.id;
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
  return <main className="login-wrap"><div className="panel login"><LanguagePicker /><h1>{m.verifyPasskey()}</h1>
    <div className="actions"><button className="primary" disabled={busy || !defaultOrganization} onClick={() => void approve()}>{m.passkey()}</button><button onClick={signOut}>{m.signOut()}</button></div>
    {error && <p className="error" role="alert">{error}</p>}
  </div></main>;
}
