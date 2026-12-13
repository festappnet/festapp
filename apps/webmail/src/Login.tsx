import { useEffect, useState, type FormEvent } from 'react';
import { namespacedEmail, type Connection } from './api';
import { offersPasskey, signInWithPasskey } from './passkey';

export function Login({ connection }: { connection: Connection }) {
  const [organizationId, setOrganizationId] = useState(connection.organizations[0]?.id ?? 0);
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);

  const [canPasskey, setCanPasskey] = useState(false);
  useEffect(() => {
    let live = true;
    setCanPasskey(false);
    void offersPasskey(connection, organizationId).then((available) => { if (live) setCanPasskey(available); });
    return () => { live = false; };
  }, [connection, organizationId]);

  async function passkey() {
    setBusy(true);
    setError('');
    try { await signInWithPasskey(connection, organizationId); }
    catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)); }
    finally { setBusy(false); }
  }

  async function submit(event: FormEvent) {
    event.preventDefault();
    const organization = connection.organizations.find(({ id }) => id === organizationId);
    if (!organization) return;
    setError('');
    setBusy(true);
    try {
      const auth = connection.client.auth;
      const result = await auth.signInWithPassword({ email: namespacedEmail(email, organization), password });
      if (result.error) throw new Error('Zkontrolujte zadaný e-mail a heslo.');
    } catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)); }
    finally { setBusy(false); }
  }

  return <main className="login-wrap"><form className="panel login" onSubmit={submit}>
    <div className="brand"><i aria-hidden>✉</i>Festapp Pošta</div><h1>Přihlášení</h1>
    {connection.organizations.length ? <>
      <label>Organizace<select value={organizationId} onChange={(event) => setOrganizationId(Number(event.target.value))}>{connection.organizations.map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}</select></label>
      <label>E-mail<input type="email" autoComplete="email" value={email} onChange={(event) => setEmail(event.target.value)} required /></label>
      <label>Heslo<input type="password" autoComplete="current-password" value={password} onChange={(event) => setPassword(event.target.value)} required /></label>
      <button className="primary" disabled={busy}>Přihlásit se</button>
      {canPasskey && <button type="button" disabled={busy} onClick={() => void passkey()}>Použít přístupový klíč</button>}
    </> : <p>Pro přihlášení je třeba nastavit organizace webmailu.</p>}
    {error && <p className="error" role="alert">{error}</p>}
  </form></main>;
}

export function Verification({ connection, signOut }: { connection: Connection; signOut: () => void }) {
  const [code, setCode] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  async function submit(event: FormEvent) {
    event.preventDefault();
    setBusy(true);
    setError('');
    try {
      const factors = await connection.client.auth.mfa.listFactors();
      const factor = factors.data?.totp.find((item) => item.status === 'verified');
      if (!factor) throw new Error('Požadovaná metoda ověření není v této relaci dostupná.');
      const result = await connection.client.auth.mfa.challengeAndVerify({ factorId: factor.id, code });
      if (result.error) throw new Error('Zadejte platný ověřovací kód.');
    } catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)); }
    finally { setBusy(false); }
  }
  return <main className="login-wrap"><form className="panel login" onSubmit={submit}>
    <div className="brand"><i aria-hidden>✉</i>Festapp Pošta</div><h1>Ověřte přihlášení</h1>
    <label>Kód z ověřovací aplikace<input inputMode="numeric" autoComplete="one-time-code" value={code} onChange={(event) => setCode(event.target.value)} required pattern="[0-9]{6}" /></label>
    <div className="actions"><button className="primary" disabled={busy}>Ověřit</button><button type="button" onClick={signOut}>Odhlásit se</button></div>
    {error && <p className="error" role="alert">{error}</p>}
  </form></main>;
}


export function PasskeyVerification({ connection, userId, email, signOut }: { connection: Connection; userId: string; email: string; signOut: () => void }) {
  const prefix = email.match(/^(\d+)\+/)?.[1];
  const defaultOrganization = connection.organizations.find(({ id }) => String(id) === prefix)?.id ?? connection.organizations[0]?.id;
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  async function approve() {
    if (!defaultOrganization) return;
    setBusy(true);
    setError('');
    try { await signInWithPasskey(connection, defaultOrganization, userId); }
    catch (reason) { setError(reason instanceof Error ? reason.message : String(reason)); }
    finally { setBusy(false); }
  }
  return <main className="login-wrap"><div className="panel login"><h1>Ověřte přihlášení přístupovým klíčem</h1>
    <div className="actions"><button className="primary" disabled={busy || !defaultOrganization} onClick={() => void approve()}>Použít přístupový klíč</button><button onClick={signOut}>Odhlásit se</button></div>
    {error && <p className="error" role="alert">{error}</p>}
  </div></main>;
}
