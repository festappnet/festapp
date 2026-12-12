# Rozesílka newsletterů přes Amazon SES

První verze rozesílky pracuje s jednou akcí, vybranými formuláři této akce a jedním ověřeným pořadatelem. Sběr zpřístupňuje funkce akce `newsletter_collection`. Odeslání vyžaduje samostatné povolení a potvrzení konkrétní kampaně.

## Rozhodnutí o doručení

Festapp spravuje odběry. Jediným poskytovatelem je Amazon SES. Worker volá [SES v2 SendEmail](https://docs.aws.amazon.com/ses/latest/APIReference-V2/API_SendEmail.html) pro každého příjemce zvlášť. Příjemce určuje databáze Festappu. [Správa seznamů SES](https://docs.aws.amazon.com/ses/latest/dg/sending-email-list-management.html) umožňuje jeden seznam na účet a nejvýše 20 témat na seznam. Každý příjemce dostane vlastní odkaz k odhlášení a vlastní výsledek doručení.

## 1. Souhlas a odhlášení

- Vycházet z [newsletter_consent.sql](../../database/functions/eshop_forms/newsletter_consent.sql). Zdroj dokládá objednávku, formulář, jednotku, čas, verzi, jazyk, revizi a název pořadatele, URL zásad a SHA-256 normalizované adresy. Archivovat přesné znění pro každou kombinaci verze a jazyka včetně dosazených údajů. Chybějící důkaz nedoplňovat odhadem.
- Vytvořit jediný interní SQL výběr pro náhled počtu, kontakty, zařazení a kontrolu odeslání. Vázat organizaci, jednotku, akci a formulář podle uložených řádků. Vyžadovat aktivní funkci akce, povolený formulář, platnou ověřenou identitu, shodu revize a shodu otisku s aktuálním e-mailem objednávky. Vyloučit demo a globálně potlačené adresy. Změna adresy nepřenáší souhlas. Nezaškrtnutý nákup neuděluje ani neodvolává souhlas. Stránky po 250 objednávkách z get_form_newsletter_contacts nejsou seznam unikátních odběratelů.
- Přidat neveřejnou historii přihlášení a odhlášení podle organizace, jednotky a otisku adresy, s časem serveru a pořadím pod zámkem. Vyžadovat platný důkaz novější než poslední odhlášení. Jeden klik zruší newslettery téhož pořadatele napříč formuláři a akcemi. Zachovat transakční zprávy i odběry jiných pořadatelů. Při smazání objednávky či formuláře současný důkaz zaniká přes CASCADE. Příjemce bez dalšího platného důkazu ihned vyřadit. Odhlášení musí přežít smazání objednávky i kampaně. Uchování minimálního auditu a výmaz řídit schválenou retenční politikou.
- Pro každý odběr použít neprůhledný náhodný token, ukládat pouze jeho otisk mimo šifrovaný obsah zprávy. Omezit jej na odhlášení daného odběru. Starý opakovaný POST nesmí odvolat pozdější nový souhlas. Ve viditelné patičce nabídnout odhlášení bez přihlášení, GET pouze zobrazí potvrzení, POST provede idempotentní změnu. Přidat HTTPS List-Unsubscribe a List-Unsubscribe-Post s hodnotou List-Unsubscribe=One-Click podle [RFC 8058](https://www.rfc-editor.org/rfc/rfc8058). Bez analytiky, úniku tokenu do logů a rozlišitelných odpovědí pro cizí adresy. Odhlášení funguje i při vypnuté funkci.

## 2. Editor, náhled a oprávnění

1. V administraci akce přidat koncept, výběr formulářů, náhled počtu unikátních příjemců a důvodů vyřazení, test, potvrzení a přehled výsledků. Znovu použít [editor a dědičnost šablon](../../lib/components/email_templates/README.md), email_authoring_provider.dart, náhled a stávající komponenty z buyer_email_dialog.dart. Změna konceptu nesmí přepsat šablonu objednávky. Doplnit lokalizované návody a katalog.
2. Využít sdílený obsah a obal v pořadí akce, jednotka, organizace. Při potvrzení zmrazit revizi předmětu, těla, obalu, banneru, jazyka, ověřeného odesílatele a odpovědní adresy. V [_shared/emailRenderer.ts](../../supabase/functions/_shared/emailRenderer.ts) rozšířit renderQueuedEmail o samostatný druh newsletter. Náhled, test a finální zpráva používají totožnou sanitizaci, proměnné a kompozici. Povolit jen výslovně schválené proměnné bez objednávek, vstupenek a plateb. Server doplní nesmazatelnou identitu pořadatele, zásady a odhlášení do HTML i prostého textu. Test používá neaktivní ukázkový odkaz.
3. Přidat typované predikáty v database/functions/user_permissions pro úpravu, test, potvrzení dávky, pozastavení a přístup k výsledkům. Samotné can_read_participant_contacts neopravňuje k rozesílce. Kontrolovat všechny formuláře před čtením, zápisem i vrácením výsledku opakovaného příkazu. Cizí formulář zamítne celou dávku. UI čte stejné schopnosti přes RightsService. Test jen na ověřenou adresu oprávněného aktéra, přes stejnou frontu a s vlastním limitem. Klient nesmí zadat seznam adres, From, konfiguraci SES ani vlastní hlavičky.
4. Kanonické SQL a dopředná migrace bez aplikačních triggerů. Uzavřít přímý přístup k tabulkám, použít RLS a omezená RPC v public. U SECURITY DEFINER nastavit search_path = public, extensions. Případné HTTP API a MCP operace sdílejí katalog, executor, autorizaci a chyby.

## 3. Potvrzení, fronta a souběh

- Server připraví omezený snímek publika s odkazy na důkazy. Deduplikovat podle pořadatele a normalizované adresy. Potvrzení váže aktéra, revizi obsahu, otisk publika, počet a čas platnosti. Změna vyžaduje nový náhled. Při překročení limitu odmítnout celý výběr bez tichého ořezu. Nové souhlasy nikdy nepřidávat do potvrzené kampaně.
- V jedné transakci ověřit oprávnění a limity aktéra, jednotky i organizace, uložit kampaň a příjemce a zavolat [enqueue_email](../../database/functions/emails/email_queue.sql) pro každou adresu. Pro první verzi omezit velikost podle zátěžového testu jedné transakce. Žádná další fronta. Po commitu probudit process-email-queue, cron řeší obnovu.
- Jedinečný klíč příkazu v rámci aktéra a akce vrací při stejném vstupu původní výsledek, jiný obsah vyvolá konflikt. Zámek revize zabrání druhému potvrzení i s jiným klíčem. Unikátní dvojice kampaň a otisk adresy, stabilní dedupe fronty z ID kampaně a příjemce. Ukládat jen reference a zapečetěný obsah. Bez adres a tokenů v telemetrii.
- Rozšířit email_intent_valid a begin_email_send. Pod společným zámkem s odhlášením znovu prověřit důkaz, identitu, oprávnění odesílajícího, stav kampaně, přepínače, potlačení a kvóty i po přípravě a při opakovaném pokusu. Odhlášení před povolením pokusu zabrání odeslání. Již předaný požadavek nelze vzít zpět. Zastavení vyřadí dosud nezahájené zprávy.
- Zachovat lease, přípravu, šifrování, finish_email_attempt a rekonciliaci. Nejasný výsledek po předání SES nereplikovat automaticky. Dohledat přes ID pokusu, události a reconcile_unknown_email. Rozlišit čekající, vyřazené, přijaté SES, doručené, vrácené, stížnosti a neznámé výsledky. Duplicitní nebo opožděná událost nesmí zdvojit počty ani obnovit potlačený kontakt.

## 4. Samostatná identita SES a provozní limity

- Teprve při schválené aktivaci ověřit vyhrazenou odesílací subdoménu v cílovém účtu a regionu, DKIM, vlastní MAIL FROM, SPF a sladění DMARC. Ověřit adresu pro odpovědi pořadatele. Zřídit samostatný configuration set pro newsletter a jeho napojení na stávající ověřený příjem událostí. Nepovolit sledování otevření a kliknutí. Značky obsahují pouze interní ID.
- V emailSender.ts, sesProvider.ts a kontrole prostředí přidat dvojici EMAIL_SES_NEWSLETTER_SET a EMAIL_NEWSLETTER_FROM. Zvolit ji výhradně podle důvěryhodného druhu zprávy. Současný sesBody přijímá jedinou adresu config.sender, proto rozšířit kontrolu přesně pro tuto dvojici. Chybějící nebo neověřená konfigurace blokuje pouze newsletter. Žádný přechod na transactional, security ani engagement. Zachovat kontrolu velikosti a injekce hlaviček. Jen process-email-queue má přístup k přihlašovacím údajům SES.
- Samostatná subdoména a sada neoddělují kvótu účtu v regionu. Číst aktuální MaxSendRate, Max24HourSend a SentLast24Hours přes dosavadní refreshQuota. Započítat lokálně rezervované pokusy bez dvojího započtení. Newsletter zařadit za provozní poštu, omezit vlastním stropem za sekundu a za den a ponechat schválenou rezervu pro přihlášení, platby a vstupenky. Při neaktuální kvótě, pauze, výpadku zpětné vazby či překročení limitu stížností zastavit marketing. Stávající globální zábrany zůstávají závazné.

## 5. Důkaz před aktivací

1. Na izolované DB přidat database/tests/emails/newsletter_test.sql a souběžné testy pro dva pořadatele, změnu adresy, smazání zdroje, dvojí nákup, změnu revize, odhlášení mezi přípravou a odesláním, nové přihlášení, odebrání role, dva souběžné příkazy a překročení limitu. Očekávat nejvýše jednu zprávu na dvojici kampaň a adresa, žádný částečný zápis při zamítnutí a funkční prioritní poštu při plné marketingové kapacitě.
2. S falešným adaptérem SES přidat supabase/functions/_shared/newsletter_test.ts. Porovnat náhled s výstupem po nahrazení tokenu, přesnou dvojici From a ConfigurationSetName, jediného příjemce, obě hlavičky, text, HTML a absenci změn u ostatních druhů. Simulovat throttling, timeout po přijetí, opakované události, stížnost, nedostupnou konfiguraci a opakované odhlášení.
3. Registrovat testy v automation/ci/checks.json a příslušných inventářích. Ověřit ve Flutter CI skutečně spuštěné případy editoru, náhledu, skrytých akcí a potvrzení. Před publikací spustit po přidání uvedených souborů následující cílené kontroly a příslušný registrovaný Flutter vstup s --concurrency=1.

   ```sh
   python3 automation/ci/run.py inventory
   node web_client/scripts/run_db_tests.js database/tests/emails/newsletter_test.sql
   deno test --frozen --lock=supabase/functions/deno.lock supabase/functions/_shared/newsletter_test.ts
   ```

4. Až po samostatném schválení ověřit v izolovaném prostředí simulátor SES a kontrolovanou schránku. Zkontrolovat surové hlavičky včetně DKIM podpisu obou odhlašovacích hlaviček, SPF, DMARC, doručení událostí do správné kampaně a vyřazení po odhlášení. Nepokračovat při chybě podpisu nebo ztrátě událostí.

## Aktivace a návrat

Nasadit dopřednou migraci, worker a UI s vypnutou rozesílkou. Dodržet [pravidla aktivace a restartu](../architecture/ai_context.md) včetně pozastavení a vyprázdnění fronty před restartem Functions, ověření workeru a get_email_delivery_health(). Nejprve povolit jedinou schválenou akci a malou potvrzenou dávku. Před rozšířením porovnat počty kampaně, fronty a událostí SES, čas čekání transakční pošty a využití rezervy.

Při problému vypnout samostatný přepínač rozesílky, zablokovat nové pokusy a vyřadit neodeslané položky. Zachovat příjem událostí, odhlášení, důkazy a řešení nejasných pokusů. Ověřit nulové nové marketingové pokusy a zdraví běžné pošty. Před případným návratem starého workeru uzavřít všechny nové druhy čekajících zpráv. Opětovné povolení neobnovuje zastavenou kampaň.

## Rozhodnout před pilotem

- Potvrdit rozsah souhlasu podle skutečného textu, pravidla nového přihlášení po odhlášení, případné dvojité potvrzení adresy a dobu uchování důkazů.
- Určit oprávněné role, potřebu druhého schvalovatele, pilotní akci, doménu, region, název sady a odpovědní schránku.
- Schválit maximální dávku, rezervu pro běžnou poštu, denní rozpočet, limity chyb a stížností a odpovědnost za řešení nejasných pokusů. Dokud nejsou stanoveny, odesílání zůstává vypnuté.
