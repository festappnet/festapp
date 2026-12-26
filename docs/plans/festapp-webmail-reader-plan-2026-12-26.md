# Čtení konverzací ve Festapp Poště

- **Předání:** Astra 6.3
- **Výchozí revize:** `4802dd4f6` na `main`
- **Podklad pro publikaci:** `dab5b35b8` po sloučení opravy prázdného konceptu
- **Ověření implementace:** standard vzhledem k izolaci obsahu e-mailů a přístupu k přílohám.

## Výsledek

Při otevření konverzace se čtenář rychle zorientuje v tom, kdo komu psal, kde začíná aktuální odpověď a kde najde soubory z celé konverzace. Rozhraní používá vzhled, ovládací prvky a terminologii Festapp Pošty. Tok **Vrátit do konceptů** je uzavřený a je mimo rozsah práce.

## Referenční chování Gmailu

Google popisuje skládání přečtených zpráv a akce Hvězdička, Odpovědět, Další a Zobrazit podrobnosti. Citovaný obsah lze rozbalit ovladačem **Zobrazit zkrácený obsah**. Přílohy dokumentace umísťuje pod konkrétní zprávu. Společný přehled pro celé vlákno vychází z Petrova požadavku. [Čtení konverzací s odečítačem](https://support.google.com/mail/answer/90559), [zobrazení citovaného obsahu](https://support.google.com/mail/answer/9259856), [přílohy ve zprávě](https://support.google.com/a/users/answer/9259846)

V uživatelově Gmailu bylo v nové kartě na pozadí ověřeno přečtené vlákno se třemi zprávami. Sbalená zpráva ukázala odesílatele, datum, hvězdičku a jednořádkový náhled. Rozbalená ukázala jméno a adresu odesílatele, odkaz pro podrobnosti pod jménem a vedle data hvězdičku, reakci, odpověď a další akce. Tlačítko pro zobrazení zkráceného obsahu bylo až za tělem odpovědi. Odpovědět a Přeposlat byly také dole pod konverzací. Ovladač podrobností otevřel panel s adresami, datem, předmětem a ověřením odesílatele. V ověřené samostatné zprávě byly přílohy pod tělem, před akcemi Odpovědět a Přeposlat. Pro Festapp použijte stejnou hierarchii informací, bez přidávání reakcí. Pravidla, kterými Gmail rozpoznává citace, nejsou z rozhraní vidět.

## 1. Sjednotit sbalenou a rozbalenou hlavičku

- `Webmail.tsx` řídí rozbalení v konverzaci. `ReaderActions.tsx` dnes skládá druhou hlavičku `MessageHeader` s příjemci, profilem odesílatele, několika akcemi odpovědi a stažením originálu. Nahraďte toto dvojí uspořádání jednou hlavičkou zprávy se dvěma stavy. Použijte stejnou hlavičku také při otevření jednotlivého e-mailu a odkazu z vyhledávání.
- Sbalený stav má jméno odesílatele, krátký náhled obsahu, datum a případnou hvězdičku. V rozbaleném stavu jméno zůstane na místě, náhled nahradí krátké „Komu…“ s ovladačem podrobností. Vpravo stačí datum, hvězdička, dostupná odpověď a nabídka dalších akcí. Plné adresy, kopie, skryté kopie, Reply-To, přesný čas a technické údaje zobrazte v podrobnostech. Profil odesílatele a stažení originálu přesuňte do nabídky nebo podrobností podle jejich významu. Aktivujte jejich stávající načtení až po vyžádání.
- Zrušte duplicitní řádek pro rozbalený souhrn, hvězdičku z horní lišty čtečky a stálé texty bez informačního přínosu. Hvězdička zůstane u příslušné zprávy v obou stavech. Udržte dostupnost potřebných akcí, upozornění na nebezpečnou zprávu a stávající omezení pro schránky bez oprávnění odesílat. Nepřesouvejte akce schránky z `ReaderToolbar` na jiné zprávy.
- Sbalení a rozbalení ovládá tlačítko s `aria-expanded` a `aria-controls`. Hvězdička, podrobnosti a další akce jsou samostatné ovladače mimo tlačítko rozbalení. Zachovejte fokus, návrat z nabídky klávesou Escape, původní volbu první zprávy a načítání starší historie. Ověřte dlouhá jména a adresy na mobilu.

## 2. Odlišit přijaté a odeslané zprávy

- Použijte drobnou směrovou ikonu u jména se srozumitelným přístupným popisem. Zachovejte „Já“ pro vlastní odeslané zprávy a jméno skutečného odesílatele pro zprávy kolegů ze sdílené schránky. Směr musí jít rozpoznat i bez barvy.
- `webmail_item_internal` v `database/functions/webmail/projections.sql` zná druh zprávy, původ importu a autorství. Odtud promítněte neutrální nebo jednoznačný směr do plné i souhrnné zprávy. Použijte stávající význam importovaných odeslaných zpráv a podložte ho testovacími daty. U nejednoznačných, konceptových a čekajících stavů zobrazujte stávající skutečný stav. Ověřte přesun do archivu či vlastního štítku. Shoda adresy odesílatele se schránkou ani `sentByViewer` samotné směr neurčuje.

## 3. Sbalit citovanou historii uvnitř zprávy

- V prezentačním toku `MessageFrame.tsx` a `markup.ts` rozpoznejte jednoznačně označenou citaci předchozí odpovědi na konci těla. Začněte značkou `<blockquote type="cite">`, kterou už vytváří Festapp Pošta, a ověřeným obalem citace z Gmailu. Formát `>` v prostém textu použijte pouze pro jednoznačný koncový blok s hlavičkou odpovědi. Nejasný text, vložené úryvky a běžné blokové citace ponechte viditelné.
- Jediný ovladač **Zobrazit citovanou historii** s ikonou výpustky rozbalí obsah dané zprávy. Musí fungovat klávesnicí a udržet stav dané zprávy při přeměření rámce, změně tématu a načtení vložených obrázků. Při prázdném viditelném těle ponechte obsah přístupný bez dalšího kliknutí.
- Použijte současný sanitizovaný rámec a jeho pravidla pro vzdálené obrázky. Interaktivní ovladač vytvoří aplikace. Obsah zprávy nesmí vytvářet ovládací prvky aplikace, rozšiřovat povolení k načtení obrázků ani přecházet do DOM aplikace. Citace se ukládají, exportují, stahují, přeposílají a vkládají do odpovědí v původním rozsahu. Změna se týká čtení.

## 4. Přidat přílohy celého vlákna

- V režimu konverzace dejte k názvu vlákna jedinou diskrétní akci **Přílohy konverzace**, pokud vlákno obsahuje soubory. Přehled označí zdrojovou zprávu podle odesílatele a data. Soubor dostupný pod konkrétní zprávou zůstává dostupný i tam. Z přehledu vynechte pouze části jednoznačně použité jako inline obsah a export originálu. Samotné CID nestačí k vyloučení souboru. Stejnojmenné soubory z více zpráv zobrazte samostatně.
- `webmail_thread_page_internal` dnes vrací maximálně 25 souhrnů a výslovně odstraňuje `attachments`. Rozšiřte existující autorizovanou operaci `thread` o příznak dostupnosti uživatelských příloh ve vlákně a vyžádaný stránkovaný pohled na metadata příloh. Použijte jedinou definici členství zpráv a shodný přístup ke schránce. Stránkujte podle stabilní dvojice čas a ID zprávy, zachovejte pořadí příloh uvnitř zdrojové zprávy. Načítejte metadata bez plných těl, podpisových URL a změn příznaku přečtení. Dlouhé vlákno musí nabídnout i soubory starších, dosud nenačtených zpráv.
- Nástroj náhledu a stažení opět používá identifikátory schránky, zprávy a přílohy. Znovu použijte `AttachmentPreview.tsx`, existující `attachment_scope` a kontrolu přístupu při každém otevření. Klient po změně schránky, vlákna nebo účtu zahodí staré výsledky a doběhnuvší odpovědi. Po odebrání přístupu či smazání zdrojové zprávy musí další čtení souboru selhat stávající cestou.

## Ověření a předání

1. Zavést společnou hlavičku a směr zprávy, pak sbalování citací, nakonec přehled příloh. Po každé etapě udržet čitelný stav UI. Odstranit překryté hlavičky, pravidla CSS a lokalizace, které přestanou mít volající. Aktualizovat český návod `apps/webmail/reading-mail.cs.md` a příslušnou anglickou dokumentaci a katalogy CS/EN.
2. Pro rozšíření SQL použít kanonické zdrojové soubory, odpovídající dopřednou migraci, registr vlastnictví a kontrolu parity. Starému klientovi ponechat výchozí tvar `thread` kompatibilní. Případné pozdější nasazení řadit od databáze ke klientovi. Zveřejnění a produkční rollout mají vlastní autorizaci.
3. Z kořene repozitáře spustit kanonické kroky přes `python3 automation/ci/run.py step <název>`. Po `webmail-install` spustit `webmail-contract`. Pro scénáře `webmail-browser-desktop` a `webmail-browser-mobile` nejprve spustit `webmail-build` a `web-install` podle `automation/ci/checks.json`. Přidat cílené případy do již provozovaných scénářů pro sbalení, přístupné ovladače, přímý odkaz, skutečnou citaci a legitimní blokovou citaci, zobrazení bez načtení nepovolených obrázků a přílohu za první stranou zpráv. Při publikaci nových testů spustit `python3 automation/ci/run.py inventory`.
4. Pro SQL spustit `node web_client/scripts/run_db_tests.js database/tests/emails/webmail_test.sql` v testovací databázi. Pokrýt povolenou i zamítnutou schránku, sdílené autorství, změnu složky, přílohy ze starších zpráv, opakovaný název a inline části. Ověřit, že načtení přehledu neoznačí zprávy za přečtené a stahování kontroluje přístup i po jeho odebrání.

Hotovo je, když se ve vlákně i v jednotlivé zprávě používá jedna kompaktní hlavička, směr je čitelný, citace lze rozbalit beze ztráty obsahu a přehled nabízí soubory i z dosud nerozbalených a starších zpráv. Hlavní nejistotou je různorodost citací od externích klientů. Každý podporovaný formát má mít potvrzený příklad a nejistý obsah zůstane viditelný.
