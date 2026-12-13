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
    const section = document.createElement('section');
    section.style.padding = '24px';
    const action = document.createElement('button');
    action.type = 'button';
    action.className = 'btn-primary';
    action.hidden = true;
    section.append(heading, action);
    root.replaceChildren(section);
    root.style.display = 'block';
    let modal;
    const dispose = () => {
        modal?.remove();
        if (section.parentElement === root) {
            section.remove();
            root.style.display = 'none';
        }
    };

    if (!SupabaseService.isCanonicalBackend) {
        action.replaceWith(Object.assign(document.createElement('p'), { textContent: text.unavailable }));
        return dispose;
    }
    const openLogin = () => {
        if (section.parentElement !== root || document.querySelector('login-modal')) return;
        modal = new LoginModal();
        document.body.append(modal);
    };
    const client = SupabaseService.getClient();
    const { data, error } = await client.auth.getSession();
    if (!root.contains(action)) return dispose;
    if (!error && !data.session) {
        action.textContent = CommonStrings.signIn;
        action.onclick = openLogin;
        action.hidden = false;
        openLogin();
        return dispose;
    }
    const launch = !error && await webmailLauncher(data?.session?.user?.id, AppConfig.organization, { allowAdministration: true }).catch(() => null);
    if (!root.contains(action)) return dispose;
    if (!launch) {
        action.replaceWith(Object.assign(document.createElement('p'), { textContent: text.unavailable }));
        return dispose;
    }
    action.textContent = text.open;
    action.onclick = launch;
    action.hidden = false;
    return dispose;
}
