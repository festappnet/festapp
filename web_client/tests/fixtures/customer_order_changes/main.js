import {createClient} from '@supabase/supabase-js';
import {LocalizationService} from '../../../src/services/localization_service.js';
import {ThemeService} from '../../../src/services/theme_service.js';
import {SupabaseService} from '../../../src/services/supabase_service.js';
import {WaitlistCommands} from '../../../src/components/forms/waitlist_commands.js';
import {loadOrderOverview,parseOrderLocation} from '../../../src/components/forms/order_overview.js';
import '../../../src/components/forms/form_component.css';
import {mountTicketTransferRecipient} from '../../../src/components/forms/ticket_transfer_recipient.js';
const config=window.customerFixture;
LocalizationService.currentLocale=config.locale;
LocalizationService.translations=await (await fetch(`/fixture/translations/${config.locale}`)).json();
ThemeService.setMode('light');
const client=createClient(location.origin,config.anonKey,{auth:{persistSession:false,autoRefreshToken:false,detectSessionInUrl:false}});
// The paid overview also subscribes to Auth for purchase-consent checks.
SupabaseService._client=client;
const host=document.querySelector('main');
if(config.transferRecipient){
 const token=window.__festappTicketTransferToken;
 delete window.__festappTicketTransferToken;
 await mountTicketTransferRecipient(host,client,token);
}else{
 await loadOrderOverview(host,new WaitlistCommands(client),parseOrderLocation(location));
}
