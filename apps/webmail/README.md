# Festapp Pošta

Jeden statický Expo webmail a Cloudflare Worker pro příjem a privátní soubory. Příchozí Worker používá úzce vymezený Edge endpoint `webmail-transport`. Odesílání běží přes kanonickou frontu Festappu a jediného SES workera `process-email-queue`. Schránky a nastavení včetně přepínače a rozpočtu zůstávají v privátním schématu `mail`. Rezervace, pokusy a měsíční spotřeba patří do odděleného schématu `billing` bez přímého přístupu přes PostgREST. Veřejné klientské RPC zůstávají v `public` a kontrolují skutečný rozsah přístupu.

## Profil odesílatele a Odeslané

U přijaté zprávy otevře tlačítko **Profil odesílatele** přehled akcí a rolí. Server vyhledá adresu z uložené zprávy ve vybrané schránce. Zobrazí jen jednoznačnou shodu v organizaci schránky a jen akce, u kterých smíte číst kontakty a spravovat účastníky. Samotné sdílení schránky tato práva neuděluje. Shoda adresy nepotvrzuje totožnost autora zprávy.

**Odeslané** obsahují ručně odeslané zprávy a importovanou odeslanou poštu. Pozvánky do týmu (šablona `TEAM_INVITATION`, typ `custom`) a automatické e-maily k objednávkám (typy `order_*`) procházejí společnou frontou mimo záznamy schránky. Automatické odpovědi v nepřítomnosti zůstávají ve vlákně a ve veškeré poště. Ze složky Odeslané je vyřazuje příznak `automatic`, který nastavuje server.

## Návrat do schránky

Při dalším otevření Pošty nebo po obnovení stránky se v tomto prohlížeči vrátíte do naposledy použité schránky a složky v dané organizaci. Odkaz na konkrétní schránku má přednost. Pokud ke schránce už nemáte přístup, otevře se první dostupná schránka. Pokud uložená složka zmizela, otevře se složka Doručené.

Při návratu do nedávno otevřené složky se seznam zobrazí hned a na pozadí se aktualizuje. Při prvním načtení složky nebo otevření zprávy uvidíte zástupné řádky. Seznamy se dočasně uchovávají v paměti otevřené karty.

Informační ikonu najdete hned vedle názvu vybrané schránky v přepínači i ve správě schránek. Zobrazuje se, když mají všechny její adresy vypnutý příjem i odesílání. Historické zprávy v takové schránce zůstávají dostupné podle vašich oprávnění.

## Vzhled zpráv

V tmavém režimu se text a pozadí zpráv bez vlastních barev přizpůsobí vzhledu Pošty. Zprávy s vlastní barvou textu či pozadí a obrázky se zobrazují v původních barvách.

## Nastavení schránky a správa pošty

V **Nastavení schránky** zkontrolujte adresu a upravte podpis nebo upozornění. E-mailový souhrn zahrnuje všechny vaše schránky v organizaci. Pokud schránku spravujete, v části **Pro všechny** nastavíte sdílené složky, štítky, pravidla a automatickou odpověď. Každou část uložte samostatně.

Ve **Správě pošty** zkontrolujte název organizace.

- **Schránky** umožňují vyhledat název, adresu nebo alias. Po založení schránky klikněte na **Přidělit přístup**.
- V části **Přístupy** uvidíte lidi s přidělenou schránkou. Dalšího člověka najděte přes **Adresář organizace**. Ověřte jeho e-mail a příslušnost k aktuálnímu týmu. Klikněte na **Upravit**, vyberte schránky, správu a adresy pro odesílání a uložte oprávnění. Přes **Náhled oznámení** zkontrolujte adresáta a obsah před odesláním.
- V části **Provoz pošty** najdete dostupnost služby, intervaly souhrnů, limity, začátek ročníku a stav domén. Přepínače se ukládají okamžitě.

## Automatické třídění spamu

V **Úpravě organizace > Pošta** správce zapne třídění a nastaví měsíční rozpočet v USD. Výchozí částka je 1 USD, funkce je po instalaci vypnutá. Cílem prvního zapnutí je jen Absolventský Velehrad (organizace 8). Když zbývá méně než 20 %, zobrazí se upozornění. Při nedostatku prostředků pokračuje běžné doručování až do zvýšení limitu nebo začátku dalšího měsíce v UTC.

Worker po schválení rezervace předá [Cloudflare Clef Flash](https://developers.cloudflare.com/workers-ai/models/clef-flash/) předmět do 200 znaků, úryvek do 2 000 znaků, doménu odesílatele, až osm domén odkazů a až čtyři dvojice popisku a cílové domény. Domény odkazů se získávají bez otevírání odkazů a bez cest a parametrů. Worker nepředává přílohy ani původní zprávu. Při volbě spamu s pravděpodobností alespoň 95 % zprávu zařadí do složky Spam, odkud ji lze vrátit. Výslovné pravidlo pro složku má přednost. Chyba, časový limit nebo nejasný výsledek doručení nezastaví. Importy ani tiché obnovení pošty se neposuzují.

Globální seznam `WEBMAIL_SPAM_ALLOWLIST_DOMAINS` ve Workeru obsahuje přesné domény `absolventskyvelehrad.cz` a `festapp.net`. Pokud [ověření na příjmu v Cloudflare](https://developers.cloudflare.com/email-service/api/route-emails/email-handler/#authentication-results) potvrdí DMARC pro stejnou doménu jako hlavička From, zpráva přeskočí rezervaci a volání Clef Flash. Z pravidel schránky se na takovou zprávu neuplatní přesun do složky Spam. Štítky, ostatní složky a ruční přesun fungují běžně.

Odhad vychází z ceníkové sazby 0,038 USD za milion vstupních tokenů před bezplatnou kvótou a slevami. Každý pokus dočasně zablokuje cenu celého kontextu 24 576 tokenů (0,000933888 USD). Jakmile model potvrdí spotřebu, do odhadu se započítají vykázané vstupní tokeny i při neplatné odpovědi. Při neznámé ceně zůstane rezervace v měsíčním limitu. Správce vidí počty kontrol, chyb a vynechání, tokeny, průměrnou dobu odezvy a čas i kategorii poslední chyby. Vyčerpání bezplatné kvóty Cloudflare a požadavek na placený tarif se liší od limitu organizace. Soukromý záznam pokusu zahrnuje verzi zadání a sazby, identifikátor pokusu a případně požadavku poskytovatele. Neobsahuje obsah zprávy ani původní odpověď modelu. Při změně ceny nebo modelu současně upravte sazbu, rezervaci a kontrolu odpovědi v SQL i Workeru.

Pokud má organizace povolený seznam zaplacených účastníků, Webmail vynechá filtrování Spamu u přesné kontaktní adresy z uhrazené přihlášky této organizace, včetně minulých akcí. Počítají se placené přihlášky ve stavu Uhrazeno nebo Odesláno. Příchozí zpráva musí projít ověřením DMARC pro svou doménu. Opakovanou shodu Webmail uchová nejvýše minutu.

Pokud má organizace automatický úklid Spamu zapnutý, zpráva se trvale smaže po 30 dnech ve složce. Zprávy, které ve Spamu byly při zapnutí, dostanou celých 30 dní od zapnutí. Přesunutím zprávy do jiné složky se odpočet zastaví. Koš má vlastní dobu uchování, ve výchozím nastavení 30 dní.

## Podrobnosti doručení

Po rozbalení detailu příchozí zprávy Worker ověří stejné oprávnění jako pro stažení jejího originálu. Adresu „Doručeno na“ převezme z obálky SMTP uložené v soukromých metadatech originálu. U starších zpráv vyžaduje shodu potvrzeného doručení v D1 se schránkou, zprávou, kontrolním součtem a obálkou v R2. Z polí Komu a Kopie nelze určit, zda šlo o skrytou kopii nebo přeposlání.

Z prvních 64 KiB originálu Worker použije pouze úplné záhlaví. U zpráv prokazatelně přijatých přes Cloudflare kontroluje první záznam Received a [první Authentication-Results](https://developers.cloudflare.com/workers/runtime-apis/handlers/email/#authentication-results) od mx.cloudflare.net. SPF se vztahuje k adrese MAIL FROM. Domény se zobrazují pouze při úspěšném ověření. U importů a chybějících dokladů nelze ověření potvrdit.

## Sestavení a kontrola

```sh
pnpm install --frozen-lockfile
pnpm run typecheck
pnpm run test
pnpm run build
pnpm run worker:check
```

Celý export vystavuje Cloudflare Worker přes binding `ASSETS`. Veřejné JS prostředí dostane jen URL kanonického API, jeho veřejný anon/publishable klíč a mapu přihlašovacích organizací. Přílohy vyžadují relaci uživatele a explicitní oprávnění k uložené schránce a zprávě.

## Překlady

Texty Pošty upravujte v `messages/cs.json` a `messages/en.json`. Oba katalogy používají stejné klíče a parametry ICU1. Paraglide je před spuštěním, testy, kontrolou typů a exportem zkompiluje do ignorovaného adresáře `src/paraglide`. Samostatnou kompilaci spustíte přes `pnpm run build:catalog`. Výchozím jazykem je čeština. Změnu jazyka na přihlašovací stránce nebo v záhlaví schránky si prohlížeč pamatuje.

## Provozní konfigurace

| Hodnota | Kde se používá |
| --- | --- |
| `SUPABASE_URL`, `SUPABASE_ANON_KEY` | Cloudflare Worker, kanonický veřejný Auth/API endpoint a jeho veřejný klíč |
| `LOGIN_ORGANIZATIONS` | Sdílený seznam organizací a ověřených adres `mailOrigin` a `appOrigin`. Pro Velehrad `[{"id":8,"name":"Absolventský Velehrad","mailOrigin":"https://mail.absolventskyvelehrad.cz","appOrigin":"https://app.absolventskyvelehrad.cz"}]`. Nasazení doplní barvy vybrané organizace a zachová ostatní položky |
| `WEBMAIL_TRANSPORT_TOKEN` | Worker a stejnojmenný Supabase Edge endpoint. Samostatný token minimálně 32 znaků |
| `WEBMAIL_STORAGE_TOKEN` | Worker a `process-email-queue`. Samostatný token k odesílaným přílohám |
| `WEBMAIL_STORAGE_URL` | `process-email-queue`, přesná HTTPS adresa Workeru |
| `WORKSPACE_IMPORT_TOKEN`, `WORKSPACE_IMPORT_ORGANIZATION` | Worker, dočasně pro ověřený import do jedné Canonical organizace |
| `WEBMAIL_WORKSPACE_ORGANIZATION` | Supabase Edge endpoint, stejná organizace jako u Workeru |
| `MAIL`, `ASSETS` | Privátní R2 pod jmenným prostorem `mail/` a statické soubory z adresáře `dist` |

Před aktivací nejdřív projdou kanonické databázové migrace a instalace Edge endpointu i proměnných společného email workeru schválenou cestou backendu. Pak se na provozní subdoménu připojí web a ověří příjem na testovací poštovní doméně. Změny prostředí Supabase procházejí zkontrolovanou migrací celé instalované Compose konfigurace s pauzou a vyprázdněním fronty. Trasy živé domény se aktivují až po inventuře současných MX, schránek, aliasů a skupin.

SES identita musí být ověřená ve stejném regionu jako současná fronta a IAM musí explicitně povolit danou identitu, adresy odesílatele a bezpečnostní configuration set s událostmi doručení. Přepínač odesílání domény se nastavuje pouze servisní operací `webmail_verify_domain` po kontrole skutečného SES stavu. Zúženou IAM politiku pro Velehrad popisuje [repo soubor](../../automation/email-delivery/ses-webmail-velehrad-iam-policy.json). Příchozí přepínač se nastavuje po ověření Cloudflare trasy. Registraci přístupových klíčů pro subdoménu provede provozovatel přes stávající evidenci ověřených auth kanálů a kontrolu konkrétního originu. DNS a IAM zkontrolovat proti živému stavu před změnami.

## Povolení pro tenant

Vybraná tenant větev nastaví `WEBMAIL_ENABLED=true` a `WEBMAIL_ORIGIN` v `automation/project.conf`. Adresa musí mít odpovídající vlastní doménu ve Wrangleru a záznam v `LOGIN_ORGANIZATIONS`. V administraci organizace se zobrazí nastavení Pošty s přístupem k tabulce uživatelů a jejich schránek. Po aktivaci organizace lze ze stejné větve spustit `bash automation/deploy_webmail.sh --build` nebo `--deploy`. U příkazu je potřeba aktuální ověřená relace organizace v chráněné proměnné `FESTAPP_WEBMAIL_ADMIN_JWT`. `--deploy` čte chráněný Worker JSON ze souboru `FESTAPP_WEBMAIL_SECRETS_FILE` a použije barvy vygenerované pro administraci stejnou tenant konfigurací. Při vypnuté větvi nebo organizaci se Expo nesestavuje.

Přihlášení členové povolené schránky otevřou Poštu z nabídky pod avatarem nebo iniciálou vpravo nahoře. Pošta se otevře na adrese `WEBMAIL_ORIGIN` v nové kartě, která používá existující přihlášení z původního okna Festappu. Správce může otevřít správu Pošty také z nastavení organizace. Obě okna ověřují přesný původ, relaci a oprávnění. Na poštovní subdoméně se otevře přihlašovací dialog přímo v Poště. Použijte e-mail a heslo svého účtu Festapp. Pokud účet vyžaduje kód z ověřovací aplikace, zadáte ho také v Poště. Po povolení metod pro poštovní doménu můžete pokračovat i přes Google nebo použít přístupový klíč registrovaný v aplikaci. Přihlášení používá existující účet a přístup ke schránkám přiděluje správce.

Ověřenou doménu lze zkontrolovat pomocí `node automation/email-delivery/webmail-domain.mjs --check DOMAIN CLOUDFLARE_ZONE_ID`. Pro aktivní poštovní doménu výhradně s Cloudflare MX může správce použít `--configure-routing` pro založení společného směrování do Workeru. Příkaz zachová živý Google MX a existující aktivní catch-all. Založení dalších schránek ve správě se pak provádí na ověřené doméně bez změny DNS. Vyhrazená testovací subdoména může používat poštovní pravidla Cloudflare pro jednotlivé adresy při stejném DNS nastavení.

Volitelné `WEBMAIL_BRAND_NAME` určuje název Pošty na poštovní doméně organizace, včetně titulku karty při načítání stránky.

Odolný příjem příchozí pošty se zapíná pro přesné domény v `WEBMAIL_DURABLE_INBOUND_DOMAINS`. Každá zvolená doména používá vlastní schválenou verzi směrování v D1. [Nasazení, obsluha a obnova příjmu](../../docs/plans/festapp-webmail-outage-recovery-RUNBOOK.md).

### Pošta v mobilní aplikaci

V aplikaci pro iOS nebo Android otevřete nabídku svého účtu a zvolte **Pošta**. Položka se zobrazí po zapnutí dané platformy v nastavení Pošty organizace a přidělení přístupu alespoň k jedné schránce. Schránka se otevře pod stejným účtem Festapp. Šipkou zpět se vrátíte z Pošty do aplikace.

Pokud v telefonu povolíte oznámení aplikace, oznámení nové zprávy zobrazí předmět a krátký úryvek, pokud má zpráva textovou verzi. Klepnutím otevřete zprávu a tlačítkem **Zpět na zprávy** přejdete do seznamu schránky. Oznámení pro jednotlivou schránku můžete vypnout volbou **Upozornění na nové zprávy** v jejím nastavení.


Při otevření Pošty s připojením začne aplikace průběžně ukládat nejnovější zprávy ze schránek, ke kterým máte přístup. Telefon uchová až 1 000 nejnovějších zpráv z každé schránky. Uložené zprávy nemají vlastní časovou expiraci. Aplikace synchronizuje po návratu k Poště a po obnovení spojení.

Bez internetu otevřete **Poštu** ze stejné nabídky účtu i po novém spuštění aplikace, pokud Festapp stále může použít dříve ověřený účet a Pošta má uložená data. Proužek **Offline** ukazuje stav připojení. V telefonu lze číst a hledat v uložených zprávách podle odesílatele, příjemce, předmětu i obsahu a omezit výsledky na konkrétní schránku nebo složku. Odesílání a změny ve schránce vyžadují připojení.

Volba **Ukládat vložené obrázky pro čtení offline** v nabídce účtu a v nabídce offline Pošty řídí stahování obrázků vložených do zpráv. Vložené obrázky mohou zabrat dohromady až 128 MiB na účet. Vypnutí volby odstraní místní obrázky, uložený text lze dál číst. Pošta ukládá data do soukromého úložiště aplikace pro daný účet a při odhlášení je odstraní.

## Import z Google Workspace

Zprávy importované z koše Gmailu zůstávají v Koši i po uplynutí běžné doby uchování. Tato lhůta začne běžet, až zprávu ve Festapp Poště znovu přesunete do Koše. Vysypáním Koše odstraníte i zprávy importované z koše Gmailu.

Připravte soukromý manifest s doménou zdrojového Workspace a jednoznačnou vazbou schránek. Každý zdroj má seznam cest k částem MBOX relativně k manifestu. Jako zdroj použijte úplný export schránky. Potvrzené skupinové archivy z jiné zdrojové domény lze přidat jednotlivě přes seznam `relatedSources` a konkrétní mapování v `mailboxes`. K dispozici může být také počet očekávaných zpráv z nezávislé inventury. U dílčího importu originálů použijte `eml` se seznamem souborů. Pokud originál nemá hlavičku `X-Gmail-Labels`, lze ověřené štítky zprávy z Gmailu uvést v `emlLabelsBySha256` pod SHA-256 daného souboru. Původní bajty EML zůstanou zachované.

```json
{
  "workspaceDomain": "example.org",
  "mailboxes": [{
    "source": "office@example.org",
    "recipient": "office@example.org",
    "mbox": ["office/Takeout/Mail/All mail.mbox"],
    "expectedCount": 314
  }]
}
```

```sh
pnpm run import:workspace manifest.json --inventory
pnpm run import:workspace manifest.json --apply
pnpm run import:workspace manifest.json --check
```

Režimy `--apply` a `--check` používají `WEBMAIL_IMPORT_URL` a `WEBMAIL_IMPORT_TOKEN` z chráněného prostředí. Počty a soulad s potvrzeními jsou v souhrnu. Chybový návratový kód ponechá běh otevřený k opravě a opakování. Přístup k importnímu rozhraní po použití vypněte na Workeru i Edge endpointu a originální Workspace export uchovejte v chráněném úložišti podle doby uchování.

## Vlákna odpovědí

Nově přijaté a importované zprávy uchovávají v interních datech až 100 posledních ID z `References`. Pokud hlavička chybí, parser připustí jako náhradu právě jedno samostatné ID v `In-Reply-To`. Při odesílání odpovědi fronta ověří syntaxi ID, zachová pořadí předků a připojí známé `Message-ID` rodiče na konec `References` a do `In-Reply-To`. Příjemci skrytých kopií zůstávají pouze v obálce.

Migrace `20261214123900` zpětně nečte uložená EML. Dříve přijaté zprávy a importy proto poskytují jen vlastní uložené ID. U vlastní pošty odeslané přes SES se mohou ID jednotlivých kopií lišit. Bez doloženého úplného `Message-ID` pro konkrétní kopii fronta nedoplňuje doménu k identifikátoru poskytovatele. V těchto případech nelze zaručit zařazení do stejného vlákna u příjemce.
