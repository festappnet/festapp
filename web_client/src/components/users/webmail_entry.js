import { AppConfig } from '../../app_config.js';
import { SupabaseService } from '../../services/supabase_service.js';
import { CommonStrings } from '../shared/common_strings.js';
import { LoginModal } from './login_modal.js';
import { webmailEntryCopy, webmailTitles } from './webmail_copy.g.js';
import { webmailLauncher } from './webmail_link.js';

export async function mountWebmailEntry(root) {
    const locale = document.documentElement.lang;
    const text = webmailEntryCopy[locale] ?? webmailEntryCopy.cs;
    const heading = document.createElement('h1');
    heading.textContent = webmailTitles[locale] ?? webmailTitles.cs;
    const action = document.createElement('button');
    action.type = 'button';
    action.className = 'btn-primary';
    root.replaceChildren(heading, action);
    root.style.display = 'block';
    root.style.padding = '24px';

    if (!SupabaseService.isCanonicalBackend) {
        action.replaceWith(Object.assign(document.createElement('p'), { textContent: text.unavailable }));
        return;
    }
    const openLogin = () => {
        if (!document.querySelector('login-modal')) document.body.append(new LoginModal());
    };
    const client = SupabaseService.getClient();
    const { data, error } = await client.auth.getSession();
    if (!root.contains(action)) return;
    if (!error && !data.session) {
        action.textContent = CommonStrings.signIn;
        action.onclick = openLogin;
        openLogin();
        return;
    }
    const launch = !error && await webmailLauncher(data?.session?.user?.id, AppConfig.organization).catch(() => null);
    if (!root.contains(action)) return;
    if (!launch) {
        action.replaceWith(Object.assign(document.createElement('p'), { textContent: text.unavailable }));
        return;
    }
    action.textContent = text.open;
    action.onclick = launch;
}
