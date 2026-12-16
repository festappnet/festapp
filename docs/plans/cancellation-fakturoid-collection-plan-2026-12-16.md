# Storno a platební výzva ve Fakturoidu

Potvrzení storna zůstává jediným příkazem, který mění rezervaci. Pro doloženou neuhrazenou zálohovku při úplném stornu Festapp ve Fakturoidu ukončí původní výzvu a podle potvrzené částky připraví novou. Zákazník dostane jedno vyúčtování s platnými platebními údaji, případně prosté potvrzení bez úhrady.

## Rozhodnutí

- Autoritou pro částku, měnu a splatnost je potvrzená revize storna a její bankovní instrukce. Rozhodnutí vychází z existujícího SQL příkazu a původní platby. Referenci přiděluje současný registr. QR sestavuje stávající renderer e-mailu.
- Původní zálohovku lze automaticky nahradit pouze při úplném stornu bez přijaté platby, s doloženým příkazem checkoutu a jednoznačnou vazbou na zálohovku Fakturoidu. K ověření patří typ dokladu, reference, stav, platby a navazující doklady. Původní doklad se označí za stornovaný a zůstane v historii.
- Částečné storno ponechává zbývající účast splatnou. Platba pod referencí storna dnes patří celá stornu. Sloučení by vyžadovalo změnu rozdělení platby a párování, proto obsluha nejprve dořeší původní doklad, včetně výzvy ke zbývající účasti. U přijaté platby nebo vydaného daňového dokladu se zachová evidence a obsluha zvolí zúčtování nebo opravný doklad podle stavu v účetnictví. Akce „Doklad je vyřešený“ uloží potvrzujícího uživatele a zpřístupní vytvoření výzvy pouze na zbývající doplatek storna. Proforma slouží k platbě. Režim daňového dokladu k poplatku určuje účetnictví pořadatele.
- Identita operace je potvrzená revize. Po nejistém vytvoření se hledá pouze podle jejího stabilního klíče. Kontrolní načtení po změně dokladu a živá kontrola účetní evidence před zveřejněním rozhodnou, zda lze odeslat e-mail. Pozdější platba zablokuje nesprávnou výzvu. Fakturoid nezaručuje podmíněné storno vázané na verzi dokladu, proto kontrola po změně zůstává nutná.
- Reconcile běží ve stávajícím autentizovaném procesu `payment-reconcile`. Běžný účetní postup a dřívější revize zůstávají čitelné. Dostupnost při vydání určuje výslovný souhlas u připojení Fakturoidu (`cancellation_collection_enabled`). Sdílená migrace nic nezapíná. Aktivace Hvězdy Mořské se aplikuje na ověřené připojení a samostatně se zapíše do release dokladu.

## Vlny a ověření

1. SQL potvrdí neměnnou revizi a uloží přípravu dokladů. Stav přípravy ovládá servisní proces, který používá existující zámek objednávky. Při pozdní úhradě nebo nejistém externím výsledku nepřejde do stavu k odeslání. Ověřit vytvoření jediné přípravy, její zámek, odklad e-mailu a opakování příkazu.
2. Adaptér Fakturoidu ověří doklad podle původního checkoutu. Doloží storno načtením zpět a při doplatku vytvoří proformu platebních instrukcí revize. Zápis před voláním brání opakování vytvoření při výpadku. Ověřit nulový výsledek, nové QR údaje, cizí doklad, přijatou platbu, navazující doklad a zotavení po ztracené odpovědi pomocí simulovaného API.
3. Po ověření worker uvolní tentýž zákaznický e-mail včetně QR kódu. Zákaznický e-mail s nedokončeným doplatkem nově do fronty nevkládáme. Historie storna ukáže přípravu nebo konkrétní překážku. Ověřit konzistenci s revizí, potlačení nesprávné výzvy po pozdní platbě, CZK a EUR a platební instrukce pouze z ověřeného výsledku.

## Naplánování kontroly dokladů

Po nasazení SQL a ověření nové verze `payment-reconcile` zkontrolujte `cron.job` v řídicí databázi `postgres`. Pokud kontrola dosud neběží, přes `cron.schedule_in_database` založte jedinou úlohu `festapp_cancellation_invoices` s intervalem `* * * * *` a cílem v ověřené aktivní aplikační databázi. Příkaz úlohy je `SELECT public.request_cancellation_invoice_reconciliation('https://api.festapp.net')`. Ověřte cíl, příkaz a poslední výsledek v `cron.job_run_details`. Prázdná fronta vrací `false` bez HTTP požadavku. Úloha spouští pouze kontrolu stornovaných zálohovek. Při návratu ke starší verzi workeru úlohu nejprve vypněte.
