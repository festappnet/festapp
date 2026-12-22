# Festapp Pošta v Expo

## Mobilní rozložení Pošty

Do šířky 700 px dáme na první řádek složky, hledání a účet. Zachováme domovský odkaz, výběr schránky a filtry období. V seznamu půjde přes iniciálu vybrat zprávu, vpravo uvidíme čas a hvězdičku. Tlačítko Napsat bude dostupné i při posunu seznamu.

V detailu uvolníme místo zprávě. Nahoře bude návrat a správa zprávy, dole odpověď a přeposlání. Na telefonu otevřeme odpověď přes celou obrazovku s odesláním a přílohou nad editorem. Na větších displejích zůstane odpověď ve vlákně. Obě rozložení sdílejí editor, ukládání a obnovu konceptů i barvy organizace. Ověříme návrat do vlákna, práci s konceptem a šířku obsahu na úzkém displeji.

## Import historie Absolventského Velehradu

**Převod celé dostupné historie všech schránek Absolventského Velehradu je podmínkou dokončení webmailu.** Rozsah zahrnuje jednotlivé a sdílené schránky, historii skupin a dostupnou poštu z archivovaných či dříve používaných adres. U každé položky zaznamenáme zdroj, aliasy, trasu doručení, dostupný archiv a cílovou schránku. Poštovní data počítáme podle schránky, do které byla skutečně doručena. Přístupy k cílovým schránkám ověříme před zpřístupněním historie.

Ověřený soupis domény `absolventskyvelehrad.cz` obsahuje dva účty Gmail a 15 primárních adres Google Skupin. Do odpovídajících schránek AV pošty jsme z prvních exportů přenesli 1 472 zpráv z 15 neprázdných zdrojů. Po doplnění novějších originálů a kontrole celé organizace eviduje AV pošta 1 478 ověřených zpráv, z toho 11 z Gmailu a 1 467 z Google Skupin. Dvě skupiny bez zpráv jsou mimo rozsah importu historie. Evidenci importu jsme porovnali se zdrojovými kontrolními součty. Historie u každé adresy zůstává dostupná ve stejné schránce i po převzetí nové pošty. Od pořízení exportů do ukončení příjmu v Googlu zbývá porovnat a doplnit přijaté i odeslané zprávy.

Import ukládá originální MIME, přílohy včetně vložených obrázků, datum, údaje o vláknu, původní štítky, složku, stav přečtení a hvězdičky, pokud jsou ve zdroji dostupné. Koncept z importu lze zkopírovat do upravitelné verze. Import sám poštu neodesílá, nespouští automatické odpovědi a neposílá upozornění na historické zprávy.

Před zápisem porovná `--inventory` počty zpráv s přehledem Googlu. Příkaz `--apply` ještě před prvním zápisem načte všechny zdrojové archivy, ověří deklarované počty, zkontroluje cílové schránky a porovná kontrolní součty dříve importovaných zpráv. Po zápisu ověří, že evidence cíle odpovídá celé dávce. K části MBOX z jednoho exportu přidáme originály EML z dávky nezdařených převodů téhož exportu. Pokud se dva exporty překrývají, před importem porovnáme identifikátory a kontrolní součty.

Převod běží po schránkách přes privátní importní rozhraní omezené na organizaci Velehradu. Lze ho opakovat se stejným exportem bez duplicit. Dokončení vyžaduje soupis všech relevantních zdrojů, porovnání počtu zpráv v každé schránce a ověření kontrolních součtů importovaných originálů v evidenci. Soupis přiřadí každé schránce i skupině ověřený export, ověřený nulový rozsah historie nebo otevřený důvod nedostupnosti. Otevřený zdroj se zahrne do zbývající práce a jeho stav ověříme znovu před dokončením. Zaznamenáme počet skutečných zpráv po schránkách a u skupin použijeme počty konverzací pouze jako kontrolu orientačního rozsahu. Při přepnutí porovnáme příchozí i odchozí poštu od času posledního snímku každého zdroje, včetně skupinových příspěvků, které dorazily těsně před vypnutím příjmu v Googlu. U čekajících příspěvků zachováme stav moderace a k jejich importu nepřipojíme žádné doručování odběratelům.

Poštovní doména `absolventskyvelehrad.cz` používá DNS Cloudflare a do přechodu přijímá přes Google MX. Na `posta-pilot.absolventskyvelehrad.cz` už jsme ověřili skutečné doručení zprávy s přílohou přes Cloudflare do Festappu. Po ověření produkčního příjmu budou nové zprávy končit ve schránkách AV pošty. Historii Googlu zachováme a před uzavřením přechodu porovnáme zprávy došlé od pořízení exportů. `akhcr.cz` je mimo rozsah webmailu a importu. Její samostatná oprava chybějícího SPF byla provedena u Hukotu a ověřena na všech autoritativních serverech.

## Přepínání schránek a ukazatele pošty

V horní liště použijeme dvouřádkový ovladač inspirovaný přepínačem obchodů v CatalogPilotu. Zobrazí název a adresu aktivní schránky, počty nepřečtených a nabídku s jasně označenou volbou. Pro delší seznam bude nabídka prohledávatelná podle názvu i adresy a vejde se na úzký displej. Barvy, kontrast a zvýraznění vycházejí z tématu organizace. [ShopSwitcher v CatalogPilotu](https://github.com/miakh/catalogpilot/blob/main/admin/src/app/shop-switcher.tsx)

Při jedné povolené schránce nebo odesílací adrese stačí textový údaj. Výběr se nabídne při více možnostech. Pokud odesílací adresa otevřeného konceptu ztratí oprávnění, zobrazíme původní adresu a nabídneme potvrzenou náhradu. Klávesnice otevře nabídku, pohybuje se šipkami, Home a End a potvrdí výběr Enterem. Escape vrátí fokus na spouštěč. Rozpracované koncepty zůstanou ve svých schránkách a aktualizace počtů zachová pořadí položek i klávesový fokus. Ověříme dotykové cíle o rozměru nejméně 44 px a celé adresy dostupné čtečce obrazovky.

Schránky s vypnutým příjmem a odesíláním se zobrazují na konci přepínače, zůstávají volitelné pro čtení historie a jejich stav je uvedený textem.

Ukazatel u schránky a vedle složky Doručené používá stejný serverový počet jednotlivých nepřečtených zpráv v Doručené poště, včetně importovaných. Při otevření konverzace se zobrazené zprávy označí jako přečtené všem členům schránky. Označení jednotlivé zprávy jako nepřečtené platí také pro všechny. Nová příchozí odpověď zůstane nepřečtená až do otevření. Server vrátí počty dávkově jen pro povolené schránky v aktuální organizaci, nezávisle na stránkování a filtrech seznamu. Nulu v nabídce skryjeme, velké číslo můžeme zkrátit na 99+ s přesnou hodnotou pro čtečku. Stav načítání a chybu zobrazíme jako odlišné stavy.

Počty a seznam se sladí po přečtení, označení jako nepřečtené, přesunu nebo obnovení zprávy a při běžné aktualizaci po návratu karty či připojení. Odpověď z dřívějšího výběru schránky se po přepnutí nebo odebrání oprávnění zahodí. Ověříme dvě identity ve stejné sdílené schránce, nepřečtenou importovanou poštu, více než jednu stránku výsledků a zachování fokusu během aktualizace.

## Detail zprávy

Otevřená zpráva využije celou plochu čtečky. Lišta při posouvání zůstane dostupná pro návrat, archivaci nebo obnovení, přesun do koše, označení jako nepřečtené a hvězdičku. Další akce nabídnou spam, složky a štítky podle možností zprávy a schránky. Ikony používají barvy tématu Festappu, mají přístupné textové názvy a klikací plochu alespoň 44 px.

Hlavička shrne odesílatele, příjemce a datum. Rozbalí úplné adresy včetně adresy pro odpověď. Nabídne odpověď, přeposlání a u dostupných originálů stažení zprávy. Odpověď všem se objeví, pokud přidá dalšího příjemce. Skrytá kopie se do odpovědi nepřebírá. Ověříme desktop i mobil, včetně návratu na původní pozici v seznamu, ovládání klávesnicí, citace v odpovědi a náhledu příloh.

Pod vláknem jsou pro vybranou zprávu také tlačítka Odpovědět, Odpovědět všem a Přeposlat. Dostupnost i adresáti odpovídají akcím v hlavičce. Odpověď z obou míst přesune kurzor na začátek textu. Na telefonu se editor otevře přes celou obrazovku. Na počítači se objeví pod poslední zprávou a tlačítko Otevřít v okně přesune tentýž editor do běžného okna. Přeposlání nadále otevře okno s kopií příloh.

**K posouzení po dokončení předchozích změn:** rychlé reakce jako vedlejší akce u konkrétní zprávy po ověření standardních odpovědí. Odchozí reakci zpracovat ve stejné frontě SES a svázat ji s přesným ID původní zprávy v `In-Reply-To`. Pro Gmail použít dokumentovanou MIME část a připojit čitelnou textovou i HTML podobu pro další klienty. Při čtení ověřit i podporu dispozice `reaction` podle RFC 9078. Reakce zobrazit ve vlákně a ověřit, že neodhalí skryté příjemce ani nerozešlou reakci na distribuční seznam. [Formát Gmailu](https://developers.google.com/workspace/gmail/reactions/format) · [RFC 9078](https://www.rfc-editor.org/rfc/rfc9078.html)

## Obnovení rozpracovaných oken

Kliknutí na Odpovědět nebo Odpovědět všem otevře editor ve vlákně bez založení konceptu. První změna obsahu, předmětu, odesílatele nebo příjemců nebo přidání přílohy spustí automatické ukládání. Pouhé otevření ani rozbalení údajů se v Konceptech neprojeví.

Web si ukládá poslední schránku a složku pro účet. Vedle stávající obnovy rozepsaného obsahu ukládá pouze identifikátory otevřených konceptů a stavy jejich oken. Po načtení ověří oprávnění a stav konceptu na serveru. Odeslaná zpráva ani koncept v koši se znovu neotevřou. Otevření stejného konceptu ze seznamu použije stávající okno včetně jeho režimu před minimalizací.

Po odchodu z vlákna zůstane rozepsaná odpověď minimalizovaná v liště své schránky. Po návratu do stejné konverzace se znovu zobrazí v rozložení pro dané zařízení, pokud ji uživatel mezitím sám neminimalizoval nebo neotevřel v okně. Přesun zachová příjemce, text, citaci, přílohy i probíhající automatické ukládání.

## Vyhledávání ve schránkách

Výchozí rozsah zahrnuje všechny schránky aktuální organizace, ke kterým má uživatel přístup. Rozsah lze omezit na otevřenou schránku. Výsledek vždy ukáže adresu své schránky a otevře zprávu s jejími oprávněními. Návrat do seznamu zachová hledaný text, stránku i pozici v seznamu.

PostgreSQL indexuje hlavičky a názvy příloh pomocí trigramů a používá vážený fulltext pro předmět, hlavičky a prvních 120 000 znaků textu zprávy. Hledání ignoruje diakritiku a podporuje začátky slov. Pokud má organizace hranici ročníku, výsledky za touto hranicí jsou před staršími. V obou skupinách rozhoduje relevance, datum, ID zprávy a ID schránky. Uživatel může najít vlastní koncepty a otevřít je ve stávajícím okně. Koncepty jiných uživatelů, spam, koš a skryté kopie se ve výsledcích nezobrazují.

## Odeslané zprávy a stav odpovědi

Odeslané zobrazují zprávy evidované v konkrétní schránce. Archiv Google Skupin není úplným přehledem osobní pošty jejich členů. Pro každou zdrojovou schránku ověříme skutečné Odeslané proti inventáři exportu a doplníme dostupné autorizované exporty. U historických zpráv použijeme vazbu `In-Reply-To` na `Message-ID` ve stejné schránce, pokud je jednoznačná. U ostatních zobrazíme „Odpověď nedoložena“.

Potvrzení od odesílací fronty hned přidá odpověď do otevřeného vlákna a zobrazí skutečný stav. Další načtení aktualizuje stejnou zprávu podle doručení. Naplánovaná odpověď zůstane označená jako naplánovaná. Změna schránky během požadavku nesmí přenést odpověď do jiného vlákna.

U nových zpráv spočítá server stav odpovědi podle `reply_to_id` a stavu doručení aktuální revize konkrétnímu adresátovi. Koncept, přeposlání a automatickou zprávu vynechá. Čekající, částečně úspěšnou a vrácenou odpověď odliší. Ověříme živé Doručené a Odeslané a práci s historií bez osobních Odeslaných.

Pro odpovědi zachováme předmět s běžným prefixem „Re:“, skutečný identifikátor rodiče v `In-Reply-To` a řetězec `References` podle RFC. Při evidenci odchozích zpráv zohledníme, že SES přiděluje vlastní `Message-ID`. Párování ověříme na doručeném originálu včetně delšího vlákna a více příjemců. [RFC 5322](https://www.rfc-editor.org/rfc/rfc5322.html#section-3.6.4) · [Amazon SES SendRawEmail](https://docs.aws.amazon.com/ses/latest/APIReference/API_SendRawEmail.html)

## Kontakt odesílatele a nevyžádaná pošta

Přístup k profilu odvodíme ze schránky a zprávy na serveru. Zobrazíme jen roli, například účastník nebo dobrovolník, kterou už smí přihlášený uživatel vidět v příslušné organizaci nebo akci. Test pokryje sdílenou schránku, nejednoznačnou e-mailovou adresu a nepovolený přístup z jiné organizace.

Ruční přesun do spamu a obnovení zůstanou dostupné. Pro budoucí zprávy doplníme přesná pravidla a samostatně vyhodnotíme důvěryhodný spamový signál příjmu. Odhlášení z odběru bude výslovná akce u ověřených distribučních zpráv. Před automatickým požadavkem ověříme původ hlaviček a omezíme cílové adresy na veřejné HTTPS bez přesměrování nebo předávání přihlašovacích údajů. [RFC 8058](https://www.rfc-editor.org/rfc/rfc8058.html)

Cloudflare ověřuje SPF, DKIM a DMARC na příjmu. Upřednostníme třídění v existujícím Cloudflare Email Workeru pomocí kombinace výsledků ověření, signálů z obálky a pravidel pro obsah. Cloudflare dokumentuje ukázková pravidla pro Worker. Kvalitu ověříme na poště Velehradu v režimu bez přesunu zpráv. Teprve podle výsledků zapneme u jednoznačných případů přesun do obnovitelné složky Spam. Originál se uloží. Výpadek hodnocení zachová běžné doručení. [Cloudflare Email Worker](https://developers.cloudflare.com/email-service/api/route-emails/email-handler/) · [Ukázka filtrování v Cloudflare Workeru](https://developers.cloudflare.com/email-service/examples/email-routing/spam-filtering/)

Výsledky z ověřeného příjmu odlišíme od hlaviček vložených odesílatelem. Jediný signál nerozhodne o přesunu zprávy. Reputační DNSBL vyhodnotíme jen pro ověřené údaje a podporovaný způsob dotazování. Cloudflare Worker nedostává ověřenou IP SMTP protistrany. Pokud pravidla nedosáhnou potřebné přesnosti, ověříme privátní Rspamd v Cloudflare Containeru za vazbou Workeru. Před nasazením změříme start po nečinnosti a ověříme náklady. Soukromý provoz na stávajícím backendu zůstává záložní možností. [Podmínky Spamhaus DNSBL](https://www.spamhaus.org/blocklists/dnsbl-fair-use-policy/) · [Síť Cloudflare Containers](https://developers.cloudflare.com/containers/configuration/outbound-traffic/) · [Protokol Rspamd](https://docs.rspamd.com/developers/protocol/)

## Architektura

Pošta bude mít jedno rozhraní v Expo Routeru a TypeScriptu. Stejný webový export obsluhuje konfigurované subdomény jednotlivých organizací, pro Absolventský Velehrad `mail.absolventskyvelehrad.cz`. Každá povolená větev nastaví `WEBMAIL_ORIGIN`, svou adresu přidá mezi vlastní domény Workeru a propojí ji s organizací a adresou aplikace v `LOGIN_ORGANIZATIONS`. Webmail určí organizaci z adresy a přímé přihlášení vede na existující přihlašovací obrazovku Festappu. Povolené metody včetně passkey, Googlu a vícefaktorového ověření určuje její stávající konfigurace. Po dokončení webmailu otevře tentýž build stávající Flutter aplikace v sekci Pošta přes systémový WebView na iOS a Androidu. Editor používá webovou komponentu s přístupem k DOM, schránce a souborům. Odkazy na schránky a vlákna budou stabilní a web poběží i v mobilním prohlížeči. [Expo pro web](https://docs.expo.dev/workflow/web/) · [Flutter WebView](https://pub.dev/packages/webview_flutter)

## Pošta v aplikaci pro iOS a Android

1. Rozšířit stávající položku **Pošta** v nabídce účtu na obě mobilní platformy. Položku zobrazit po potvrzení aktivace organizace, jejího přepínače pro danou platformu a přístupu uživatele alespoň k jedné schránce.
2. Otevřít stejný webmail v systémovém WebView. Převzít přihlášení z aplikace přes relaci vázanou na stejný účet a stejný dokument povoleného originu. Přístupový token předávat jen v paměti. Webmail dál ověřuje oprávnění k obsahu přes stávající API. Po odhlášení nebo změně relace odstranit WebView. Pro soukromá data konceptů použít na mobilu paměť dokumentu.
3. Na iOS i Androidu ověřit viditelnost položky, otevření schránky a zprávy, základní práci s přílohami, odkazy ze zpráv, návrat do aplikace a ukončení přístupu po odhlášení. Ověřit i účet bez schránky a vypnutý přepínač platformy.
4. První vydání omezit na Absolventský Velehrad (organizace 8). Nejprve doručit kompatibilní webmail, pak vydat mobilní verze a zapnout oba přepínače v existující konfiguraci pošty organizace. Stejnými přepínači lze mobilní vstup vypnout.

## Push upozornění na novou poštu

1. Po uložení nové příchozí zprávy vytvořit záznam pro stávající OneSignal doručování. Ověřit členství a předvolbu upozornění při zařazení i před odesláním. Při duplicitním doručení, importu, spamu a koši se upozornění nevytvoří. Nedostupnost push nesmí zablokovat doručení e-mailu.
2. Vybrat jen zapnutá předplatná iOS a Android u správného OneSignal účtu v aplikaci dané organizace. Použít minimální verzi, která umí na klepnutí otevřít Poštu. Do oznámení vložit předmět a nejvýše 120 znaků z textové verze zprávy. Zobrazení náhledu na zamčené obrazovce se řídí nastavením telefonu.
   Mobilní aplikace Velehradu využívají stávající OneSignal aplikaci `absolventskyvelehrad` (`7837e2c3-6e5e-463c-9672-4db6c55888da`) s aktivními kanály APNs a FCM. Webová konfigurace OneSignalu má vlastní ID.

3. Po klepnutí načíst stejnou mobilní stránku Pošty. Aplikace ověří přihlášený účet a server ověří přístup ke schránce i zprávě. Zobrazit adresovanou zprávu ve vlákně a umožnit návrat do schránky. Ověřit spuštění ze zavřené aplikace, klepnutí při otevřené aplikaci a účet bez přístupu.
4. Pro další podepsanou iOS verzi použít stabilní Xcode 27 a iOS SDK 27 nebo novější. Ověřit SDK a minimální iOS přímo v archivní aplikaci. Dosavadní cílový iOS 15.6 splňuje novou hranici Applu. Ověřit zpracování nové IPA v App Store Connect a ověřit, že Apple po doručení znovu nehlásí ITMS-90725.
5. Po vydání pro Absolventský Velehrad poslat zkušební poštu do schránky s výslovným souhlasem vlastníka. Ověřit OneSignal, klepnutí na obou platformách, návrat do schránky a vypnutí oznámení pro adresáta.

Backend bude používat stávající Festapp Auth, kanonický Postgres, autorizované RPC a Edge Functions. Nové tabulky pošty, schránek, oprávnění, zpráv, konceptů, fronty úklidu, auditu a evidence importu patří do privátního schématu `mail`. Přístup jde přes úzce vymezená RPC v `public` podle databázové konvence Festappu. Existující společná fronta a pravidla pro SES se dál používají ze stejného kanonického místa. Použije privátní R2 s přístupem přes schválenou úložnou vrstvu Festapp. Před zvolením konkrétního adaptéru ověříme podporu generických souborů a streamování originálů pod [kanonální správou souborů](../architecture/ai_context.md). Příjem zajistí Cloudflare, odesílání existující fronta `public.email_messages` a worker `process-email-queue` s Amazon SES.

## Překlady

Expo webmail použije Paraglide JS v2 a projekt inlang s formátem ICU1 stejně jako Mendelio Voice. Obsah budou tvořit vlastní české a anglické katalogy Festapp Pošty. Build nejdřív z katalogů vygeneruje typované volání překladů. České znění funguje jako výchozí. Jazyk lze změnit ve webmailu a výběr se zachová při dalším otevření. Přeložené budou i stavové zprávy, chyby a přístupné názvy ovládacích prvků. Krátké texty vstupu do webmailu v administraci Flutteru se generují ze stejných katalogů do Dart souboru při přípravě zdrojů. Tím tato administrace použitelně funguje i ve větvích, kde se Expo nesestavuje. Obsah zpráv, adresy a názvy schránek zůstávají tak, jak jsou uložené.

## Rozsah první verze

- **Správa pošty** zahrnuje ověřené domény, více organizací, osobní a sdílené schránky, aliasy, oprávnění ke čtení, odesílání z konkrétní adresy a správě. Správce vidí stav DNS, příjmu a odesílání. Jeden přihlášený uživatel může být členem více osobních a sdílených schránek, případně schránek ve více organizacích podle členství ve Festappu. Přepínač schránky je v horní liště na desktopu i v mobilním prohlížeči. Přepnutí vybere odpovídající složky, štítky a povolené adresy odesílatele. Nepřečtené zprávy a koncepty zůstávají přiřazené správné schránce. Sdílená schránka zobrazuje autora odeslané odpovědi a upozorní na novou odpověď kolegy při rozepsaném konceptu.
- **Schránka** zahrnuje Doručené, Odeslané, Koncepty, K odeslání, Archiv, Spam a Koš, vlastní složky a štítky, hvězdičky, přečtené a nepřečtené zprávy, hromadné akce, přesun a obnovu. Vyhledávání pokrývá odesílatele, příjemce, předmět, text a názvy příloh. Filtry zahrnují datum, přílohy a stav přečtení. Vlákna zobrazují jednotlivé odpovědi a jejich původní adresáty v rozsahu oprávnění.
- **Psaní** zahrnuje výběr adresy odesílatele, Komu/Kopie/Skrytá kopie, doplňování adres, podpis, odpověď, odpověď všem, přeposlání a naplánované odeslání se zrušením do převzetí workerem. Editor umí základní formátování, nadpisy, seznamy, citace, odkazy, vložení formátovaného i čistého textu a klávesové zkratky. Podporuje obrázky v těle zprávy, vložení ze schránky, více příloh přetažením a systémový výběr souborů nebo fotek na mobilu.
- **Koncepty a přílohy** se ukládají průběžně. Uživatel vidí, zda se koncept právě ukládá, čeká na spojení, potřebuje jeho zásah, nebo je potvrzený serverem. Stav jednotlivých příloh zahrnuje průběh, chybu, opakování a odebrání. Text uživatel uvidí i po obnovení aplikace nebo po přechodu na jiné zařízení, jakmile je uložený na serveru.
- **Notifikace a základní automatizace** zahrnují upozornění ve webmailu, počet nepřečtených zpráv, nastavení po schránkách, jednoduchá pravidla pro štítkování či přesun a automatickou odpověď v nepřítomnosti s ochranou proti smyčkám. Mobilní push využívá stejná oprávnění a preference a obsahuje krátký náhled zprávy.

První vydání je kompletní webmail. Integrace do Flutteru naváže na hotový web a stejné API. IMAP, POP3 a přístup ke schránce z Outlooku nebo Apple Mailu tvoří samostatný rozsah. Kalendář a synchronizace kontaktů patří do samostatného rozhodnutí.

Otevřený seznam zpráv a zobrazené vlákno se v popředí automaticky aktualizují nejpozději při dalším patnáctisekundovém načtení. Načtení se vyvolá také při návratu do karty a po obnovení připojení. Aktualizace zachová výběr zpráv, které jsou stále na stránce, a ponechá rozepsaný koncept otevřený. Automatický test na desktopu i mobilu ověřuje novou nepřečtenou zprávu, odpověď v otevřeném vlákně a zobrazení zprávy po návratu sítě bez obnovy stránky.

## Zapínání a konfigurace

- **Organizace.** Pošta je ve výchozím stavu vypnutá a oprávněný správce ji může zapnout samostatně pro každou organizaci. Nastavuje domény, schránky, aliasy, oprávnění, kvóty, retenci a oznámení. Změny včetně zapnutí a vypnutí se zaznamenají do auditu.
- **Kanály.** Webmail se zpřístupní po aktivaci organizace. Budoucí zobrazení v mobilní aplikaci se bude zapínat samostatně po organizacích a platformách, aby šlo web provozovat bez čekání na mobilní vydání. Navigace zobrazuje stav z dostupných oprávnění. Přístup kontroluje server i při vstupu přímým odkazem a při otevření z notifikace.
- **Vypnutí.** Vypnutí Pošty zablokuje čtení a nové uživatelské operace a zastaví čekající ruční odesílání i automatizace před převzetím workerem. Dokončení již převzatého odesílání se nadále eviduje. Uložené zprávy, koncepty a fronta se zachovají podle nastavené retence. Čekající zprávy zůstanou v pozastaveném stavu a po zapnutí vyžadují kontrolu před opětovným odesláním. Příjem pokračuje do úložiště, dokud správce samostatně nepozastaví příjem nebo nezmění směrování. Rozhraní tento stav výslovně ukáže a přepnutí příjmu má ověřený výsledek pro odesílatele. Při změně se ověří izolace ostatních organizací a transakčních e-mailů.

## Pošta v administraci organizace a nasazení podle větve

V běžném webovém Festappu nabídnout tlačítko Pošta pouze přihlášeným uživatelům s přístupem k povolené schránce. Otevřít nakonfigurovanou subdoménu Pošty ve stejné ověřené relaci včetně stávajícího ověření účtu. Původní okno Festappu spravuje obnovu relace a předává krátkodobý přístupový token pouze ověřené kartě Pošty. Ověřit přechod bez zadávání hesla, odmítnutí jiného původu a odpojení po odhlášení nebo změně účtu.

Stávající webová administrace organizace má sekci Pošta. Oprávněný správce v ní zapíná službu a otevře Správu pošty pro stejnou organizaci. Přehled přidělených schránek najde v části Přístupy. Přehled je tabulka s vyhledáváním, se sloupcem E-mailové schránky a úpravou po uživatelích. Najednou lze přiřadit více schránek, odděleně nastavit čtení, správu a odesílání jako konkrétní adresy či aliasy. Změny jsou atomické a auditované. Při souběžné úpravě dbá editor na revizi a správce načte aktuální stav před dalším uložením. Stejná správa je použitelná na úzkém mobilním displeji.

`WEBMAIL_ENABLED` v `automation/project.conf` je ve výchozím stavu vypnutý a přenáší se z konkrétní tenant větve do stávající webové administrace. Samostatný releasový příkaz se na vypnuté větvi ukončí před instalací závislostí nebo buildem Expo. Při zapnuté větvi ještě ověří autoritativní povolení organizace v databázi, původ tenant větve a kanonickou CI bránu. Vypnutá organizace se z buildu i nasazení vynechá. Existující ticketingový frontend má vlastní build.

Poštovní infrastruktura se ověřuje jednou pro doménu. Schránky i aliasy na ověřené doméně vznikají změnou konfigurace Festappu. Podpis DKIM a MX se nastavují pro doménu. Na doménách obsloužených výhradně Email Routingem Cloudflare lze použít společné směrování do mail Workeru a nové adresy i aliasy pak Worker zjistí z databáze. Pro pilotní poštovní subdomény Cloudflare použijeme adresní směrování podle pravidel poskytovatele. Velehradské Google MX se přepíná až podle ověřeného plánu všech používaných adres a skupin. Odesílatele ověřuje SES doménovou identitou a využije schválenou IAM politiku. Chování konfigurační sady a příjem potvrzení se ještě prokážou skutečným odesláním z aliasu. Všechny tyto zprávy včetně automatických odpovědí a naplánovaných zpráv odcházejí jedinou společnou frontou se stávajícími kvótami Amazon SES a prioritami systémové pošty.

Před přepnutím hlavního MX ověříme skutečné příchozí SMTP na vyhrazené adrese. Pro přesné ověření připraveného pravidla použijeme `node automation/email-delivery/webmail-domain.mjs --check-address ZONE_DOMAIN ZONE_ID ADDRESS RULE_ID`. Na vyhrazené subdoméně se ověřuje stav Email Routing a MX záznamy přímo pro doménu příjemce. Po aktivaci Email Routing na pilotní doméně lze zapnout pouze ověřené adresní pravidlo příkazem `--enable-address` se stejnými argumenty. Úspěšná kontrola nastavení musí být doplněna ověřením doručení zprávy a její přílohy ve správné schránce.

### Přechod hlavní domény Velehradu

Po přechodu doručí Cloudflare nové zprávy přímo do příslušných schránek AV pošty. Přístup k poště se spravuje ve Festappu podle oprávnění ke schránce. Příjem a rozesílání přes Google Skupiny ukončíme až po ověření produkční trasy. Adresy bývalých skupin dál fungují jako běžné sdílené schránky na původních adresách. Příjem i běžná ochrana proti spamu probíhají v cílové poštovní infrastruktuře.

1. Porovnat všechny živé primární adresy a aliasy se schránkami organizace Velehradu. U každé používané schránky ověřit, že má určeného pracovníka s přístupem a podle jeho role případně s právem odpovědět. Členství v Google Skupině samo o sobě neurčuje přístup k celé historii ve Festappu. Dočasný přístup správce ke čtení evidujeme po schránkách a odebereme ho u každé schránky po ověření přístupu osoby, která ji přebírá.
2. V Googlu ověřit pravidlo pro jedinou testovací adresu `posta-test@absolventskyvelehrad.cz`. Použít výchozí směrování s povinnou volbou jednoho příjemce obálky. Zpráva má projít přes ověřený TLS server zkušební subdomény do stejné schránky v AV poště. Po ověření připravit přesný seznam adres a typů Google účtů pro zprávy poslané interně i podle starého MX. Zpráva má pokračovat do AV pošty bez kopie pro původní Google Skupinu. Při ukládání pravidla ponechat testovací Cloudflare trasu vypnutou. Zapnout ji až po novém načtení uloženého pravidla a kontrole, že je v něm stále přesná adresa příjemce. Pokud Google adresu při uložení nezobrazí, pravidlo vrátit a porovnat protokol doručení. [Výchozí směrování v Google Workspace](https://knowledge.workspace.google.com/admin/gmail/advanced/set-up-default-routing-for-your-organization)
3. Na Cloudflare připravit směrování hlavní domény do Workeru. Pravidlo je zatím vypnuté. Před změnou MX ověřit, že Cloudflare směruje na správný Worker, Festapp příchozí adresy přijímá a neznámou adresu vrací s chybou. Zachovat stávající DNS záznamy pro používané odesílatele, sloučit SPF do jediného záznamu a zaznamenat původní stav pro návrat. [Přechod na Cloudflare Email Routing](https://developers.cloudflare.com/email-service/configuration/domains/#move-to-email-routing-from-another-provider)
4. Nastavit na hlavní doméně výhradně Cloudflare MX a ověřit živé doručení z externího i interního účtu na původní adresy. Ověřit aliasy, více příjemců, přílohy a zpracování opakovaného doručení. Po doběhnutí DNS cache ověřit, že doručené zprávy vznikají pouze ve Festappu a Google Skupiny nedostávají nové příspěvky. Uzavřít import rozdílové historie a zachovat původní data Google Workspace.

### Zobrazení pošty podle ročníku

AV pošta počítá ročník 2027 od 1. září 2026 místního času. **Doručené** zobrazují všechna období a zahrnují importované příspěvky ze skupin, které uživatel nepřesunul a které nečekají na moderaci. **Odeslané** a **Archiv** zůstávají samostatně dostupné.

Filtr **Období** nabízí aktuální ročník, minulé ročníky a vlastní rozsah. Hranici ročníku určuje nastavení organizace. Aktivní období je přímo na ovládacím prvku a lze ho zrušit. Dříve uložené pohledy historie přejdou do Doručených, případně s filtrem Minulé ročníky. Složka, datum, štítky a stav originálů se při zobrazení nemění.

### Čitelnost seznamu zpráv

Na široké obrazovce má jeden řádek zprávy ukázat odesílatele, předmět, úryvek a čas na stejné úrovni. Ovládací prvky a čas mají kompaktní šířku, aby hlavní prostor patřil předmětu a úryvku. Nepřečtené zprávy jsou rozeznatelné podle písma i stavu řádku. Koncepty, přílohy a výsledky z více schránek si zachovají informaci potřebnou pro otevření správné zprávy. Mobilní seznam dál používá rozložení pro malou obrazovku.

Ve světlém i tmavém režimu mají pozadí seznamu, vedlejšího panelu a aktivních řádků odlišitelné odstíny odvozené od nastavení Festappu. Ověřit čitelnost na širokém desktopu i mobilu, práci s klávesnicí, delší adresy a hledání napříč schránkami.

### Kontrola přístupů pro nový ročník

Správa zobrazuje zvlášť skutečné přístupy ke schránkám a adresář uživatelů, ze kterého správce vybírá při udělování přístupu. U Velehradu se tým nového ročníku kontroluje podle potvrzeného listu v kontaktní tabulce. Každé přiřazení spojuje konkrétní účet Festappu a adresu schránky. U shody ověřit účty a aliasy podle e-mailu a organizace. U rozdílů před změnou ověřit, zda jde o starší provozní přístup, archivní schránku nebo současnou výjimku správce.

Porovnání připravit před změnami jako přehled přístupů k ponechání, přidání, odebrání a ověření. Právo odesílat nebo spravovat schránku vyžaduje doložené určení role. Skutečné změny použijí stávající správu přístupů, která kontroluje revizi a zapisuje audit.

## Datové a provozní záruky

### Organizace a přístup

Doména má jednoho vlastníka a příchozí adresa ukazuje na konkrétní schránku. Každý dotaz ověřuje organizaci, skutečného vlastníka uloženého objektu a požadovanou operaci, včetně hledání, stažení příloh, notifikací a změn adresy odesílatele. Použijeme kanonické predikáty oprávnění v `database/functions/user_permissions/`. Přístup administrátora ke konfiguraci domény a přístup k obsahu schránek jsou zvláštní oprávnění. Stav přečtení patří zprávě ve schránce. Hvězdičky a preference upozornění patří uživateli. Při revokaci se aplikace přepne do stavu bez přístupu a odstraní příslušná lokální data.

### Koncepty a odeslání

Koncept má stabilní identitu a revizi. Klient ukládá po krátké prodlevě a drží krátkodobou obnovitelnou kopii nepotvrzených změn v úložišti omezeném na účet a schránku. Ověříme obnovu po nečekaném zavření prohlížeče. Při konfliktu zařízení zachováme obě verze a uživatel si vybere nebo je sloučí. Ukládání po zavření aplikace je pouze doplněk k průběžnému ukládání.

Příloha dostane serverovou identitu až po ověření nahraného souboru. Při odeslání server zkontroluje revizi konceptu i připravenost všech příloh. V jedné transakci uloží neměnnou kopii zprávy, příjemce a přílohy a vytvoří položku ve stávající frontě. Opakování téhož potvrzeného požadavku vrátí stejný výsledek. Ztracenou odpověď od SES zpracuje stávající mechanismus pro nejasný výsledek. Ruční opakování nabídneme až podle něj. Fronta bude mít limity podle organizace a schránky a zachová kapacitu pro vstupenky a přihlašovací e-maily.

Editor vytváří čistý text i bezpečné HTML. Vložené obrázky využijí stávající podporu MIME příloh s Content-ID v [SES adaptéru](../../supabase/functions/_shared/sesProvider.ts). Ten dnes posílá jednomu příjemci z nakonfigurované adresy. Přidáme samostatný typ zprávy ve stejné frontě, ověření oprávněné adresy odesílatele a doručení evidované po příjemcích. Test webmailu s reálným doručením ověří, jak při tomto modelu zachovat viditelné adresy Komu a Kopie oddělené od SMTP příjemců, chránit Skrytou kopii a přidat `In-Reply-To` a `References`. Výchozí kontrola odesílatele u systémové pošty zůstane součástí společného workeru. Pro spárování externí odpovědi ověříme skutečné `Message-ID` doručené zprávy, protože ho SES přiděluje. Stav odesílání ukazuje zařazení do fronty, přijetí u SES, potvrzení přijímajícím serverem nebo nedoručení. Bounces a stížnosti musí být provázané s příjemcem a pravidly pro další odesílání. [Hlavičky v Amazon SES](https://docs.aws.amazon.com/ses/latest/dg/header-fields.html) · [Události Amazon SES](https://docs.aws.amazon.com/ses/latest/dg/monitor-using-event-publishing.html)

### Příjem a uchování

Cloudflare Worker směruje podle skutečného SMTP příjemce. Pro každou aktivní doménu ověříme příchozí trasu, zachování existujících poštovních směrování a odmítnutí neexistujících adres. Nejdřív se trvale uloží originál `.eml` a evidenční záznam s identitou příjemce. Teprve poté se dokončí příjem a naváže opakovatelné zpracování MIME, vláken, indexace a notifikací. Test výpadku ověří skutečné chování Cloudflare při selhání zápisu a přerušení mezi R2 a Postgres. Kde potvrzení nebo redelivery nejsou prokázané, vyřešíme trvalý příjem a obnovu před aktivací produkčního MX.

Opakované doručení nesmí vytvořit stejný záznam ve stejné schránce ani potlačit doručení do druhé oprávněné schránky. `Message-ID` samo o sobě nestačí jako klíč. Vlákna vychází z hlaviček zpráv a zůstávají uvnitř oprávněného rozsahu. Příchozí zprávy a přílohy zpracujeme s velikostními limity, kontrolou typu obsahu a karanténou. HTML zprávy se zobrazí izolovaně, vzdálené obrázky jsou ve výchozím stavu vypnuté. Log upozornění neukládá text zprávy. Krátký náhled se načte při odesílání po ověření oprávnění. Zobrazený limit příloh zohlední MIME kódování i limity zvoleného odesílacího adaptéru. Cloudflare uvádí 25 MiB pro celou příchozí zprávu. [Rozhraní Cloudflare](https://developers.cloudflare.com/email-service/api/route-emails/email-handler/) · [Limity Cloudflare](https://developers.cloudflare.com/email-service/platform/limits/)

Správa ukládání zahrne kvóty, retenční pravidla, vyprazdňování koše, audit správy a odeslání, zálohy i ověřenou obnovu dat, objektů a vazeb mezi nimi. Provoz sleduje zpoždění příjmu, stáří čekajících zpráv, opakovaná selhání zpracování, nedoručení a dopad ruční pošty na transakční frontu.

## Rozložení schránky při posouvání

1. V živém Gmailu při posouvání dlouhého seznamu zůstaly záhlaví, navigace složek a akční lišta na místě. U otevřené testovací zprávy zůstal při odpovědi čitelný originál a kopie citace v editoru šla rozbalit. V rozhraní Festappu použít stejné principy ovládání a jeho vlastní konfiguraci barev a značky.
2. Na desktopu ponechat hledání, účet a navigaci složek na místě. Seznam a otevřená zpráva využijí samostatnou posuvnou pracovní plochu. Nabídky, akce a editor zůstanou dostupné i u dlouhých složek. Návrat ze zprávy obnoví pozici seznamu a klávesový fokus. Na úzké obrazovce se pošta zobrazí v jednom sloupci s ovladatelným panelem složek.
3. U odpovědi a odpovědi všem nechat psaný text nad sbalenou citací původní zprávy. Ověřit rozbalení citace, zachované formátování a atribuci, odstranění citace, obnovení konceptu a výslednou zprávu v HTML i prostém textu. Zkontrolovat adresáty, vazbu na vlákno a přeposlání s přílohami.
4. Ve světlém režimu ověřit dlouhý seznam, otevření a návrat, záhlaví a boční panel při posouvání, stránkování, filtry, přílohy a souběžné koncepty. Zachytit desktop a mobil s českými ukázkovými daty.

Rozložení patří do sdíleného webmailu. Adresu webmailu, značku a případná odlišná nastavení dodá organizace svojí konfigurací. Příchozí zprávy směruje Cloudflare podle SMTP adresáta do odpovídající schránky a odeslané zprávy obsluhuje společná fronta Amazon SES. Přechod hlavní domény Velehradu se řídí ověřením popsaným výše.

## Rozdělení nastavení podle rozsahu

Nastavení schránky ukáže její adresu. Osobní volby a společné nastavení správců mají oddělené formuláře s vlastním uložením. Přepnutí zachová rozepsané hodnoty. Uložení podpisu neodešle pravidla ani automatickou odpověď. Souhrn nepřečtených zpráv je osobní volba pro celou organizaci.

V **Nastavení schránky > Moje nastavení > Odesílání** vyberte vlastní **Výchozí adresu odesílatele**. Pro odpovědi můžete použít ověřenou adresu doručení, a to i u skryté kopie nebo přesměrované zprávy. Pokud Pošta adresu neověří nebo z ní nemůžete odesílat, použije výchozí adresu. Pro jednorázovou změnu vyberte adresu v poli **Od**. Pokud adresa konceptu přestane být dostupná, Pošta zachová obsah a před odesláním vyžádá dostupnou adresu. V prohlížeči můžete editor zavřít a místní úpravy znovu otevřít v Konceptech na stejném zařízení. V mobilní aplikaci Festapp jsou tyto úpravy dostupné, dokud je Pošta otevřená. Čekající zprávu pozastavenou po odebrání oprávnění vraťte do konceptů a potvrďte odeslání znovu.

V **Nastavení schránky > Nepřítomnost** může správce zapnout nepřítomnost pro celou schránku. Pokud začátek nevyplníte, začne ihned. Bez vyplněného konce trvá do vypnutí. Termín se zadává v časovém pásmu zařízení. Pokud chcete během nepřítomnosti odpovídat na příchozí zprávy, zapněte automatickou odpověď a zadejte její text. Pruh nad zprávami ukazuje aktivní nebo plánovanou nepřítomnost a stav odpovědí. Správce z něj může přejít přímo k úpravě. Po vypnutí nepřítomnosti zůstane text odpovědi uložený pro příště.

Správa pošty uvede název organizace a nabídne Schránky, Přístupy a Provoz pošty. Úprava schránky, změna oprávnění a náhled oznámení vždy nahradí seznam. Výchozí přehled přístupů zobrazuje účty s přidělenou schránkou. Využívá řazení podle přístupu před stránkováním v databázi. Adresář organizace zahrnuje i další účty a sám o sobě nedokládá účast v konkrétním ročníku. Správce před uložením ověří správný účet a rozsah oprávnění.

Správce schránky může v **Nastavení schránky > Aliasy** přidat až pět aliasů. Stejnou část otevře tlačítkem **Spravovat aliasy** v **Moje nastavení > Odesílání**. Zadejte část před zavináčem a vyberte doménu s ověřeným příjmem. Adresa, kterou už používá některá schránka jako hlavní adresu nebo alias, je obsazená. Pošta na alias chodí do téže schránky. Odebrání potvrďte tlačítkem **Odebrat alias** u konkrétní adresy. Pokud měníte adresu, nejprve přidejte nový alias a potom odeberte původní. Správce schránky může z aliasu rovnou odesílat, pokud je na doméně povolené odesílání. Oprávnění pro ostatní členy a pro hlavní adresu nastavte v **Přístupech**.

V **Správa pošty > Schránky** otevřete existující schránku. Uvidíte hlavní adresu, aliasy a stav příjmu a odesílání. Pod volbou **Přidat alias** vyplňte část před zavináčem, vyberte doménu s ověřeným příjmem a zkontrolujte celou adresu. Pošta na obě adresy chodí do stejné schránky. V **Přístupech** můžete odesílání z aliasu povolit i ostatním členům schránky. Správci schránky toto oprávnění mají automaticky. Odebráním aliasu zaniknou oprávnění z něj odesílat. U domén s trvalým příjmem Pošta při novém doručení ověřuje adresu v hlavním registru. Při výpadku použije známé trasy z úplného snímku. Po odebrání nebo přesměrování adresy správce poštovního provozu aktualizuje příjmové trasy. [Postup aktualizace příjmových tras](festapp-webmail-outage-recovery-RUNBOOK.md).

## Zpřístupnění schránek

Správce přiřazuje přístup ke schránce konkrétnímu účtu organizace. Potvrzeného člena schránky lze upozornit jedním e-mailem se seznamem všech jeho schránek. Náhled ve Správě pošty ukáže adresáta, odkazy na web a aplikaci a stručný postup přihlášení a výběru schránky. Testovací e-mail se odešle na adresu právě přihlášeného správce. Oznámení odchází běžnou doručovací frontou až po výslovném potvrzení. Odkazy do obchodů lze nastavit pro konkrétní tenant.

## Společné ověření hotového webmailu

Schránka zobrazuje zprávy v tabulce. Otevření zprávy nahradí tabulku samostatným čtecím pohledem a návrat zachová složku, hledání, filtry i pozici v seznamu. Obrázky, PDF a textové přílohy mají náhled v přístupném modálu ze stejné soukromé cesty jako stažení. Přiložený kód HTML a SVG zůstává souborem ke stažení.

Pole Komu, Kopie a Skrytá kopie nabízí adresy z nedávné historie vybrané schránky včetně importované odeslané pošty a kontakty účastníků akcí, které má uživatel oprávnění číst. Návrhy vynechávají soukromé adresy z historických skrytých kopií a fungují s více adresáty, klávesnicí i dotykem. Nabídka účtu vpravo nahoře zobrazí iniciálu, jméno a adresu právě přihlášeného uživatele a odkaz do Festappu podle konfigurace zvolené organizace.

Potvrzené adresáty zobrazují samostatné štítky se jménem a adresou. Každý štítek jde odebrat samostatně myší, dotykem nebo klávesnicí. Více adres lze vložit najednou. Rozepsané hledání zůstává oddělené od potvrzených adresátů. Opakovaná adresa ve Skryté kopii zůstává v původním poli a nedostane se do viditelných adresátů.

Našeptávání hledá jméno i samostatné příjmení bez ohledu na diakritiku a pořadí slov. U jednoznačného kontaktu z adresáře zobrazí roli správce organizace a členství v jednotce s rolí podle stávajících oprávnění přihlášeného uživatele. U adres z historie pošty se zobrazí jen poštovní údaje. Popisky rolí se nepřenášejí do konceptu ani do odeslané zprávy.

Velehrad používá název AV pošta nastavený v `WEBMAIL_BRAND_NAME` na své produkční větvi. Název se promítne do přihlášení, záhlaví a titulku karty. Při psaní zůstává na desktopu dostupný seznam nebo čtená zpráva. Editor je na desktopu ukotvený vpravo dole. Kliknutím na jeho pruh s předmětem se zvětší nebo vrátí do původní velikosti. Rozpracované koncepty mají vlastní stav a průběžné ukládání. Zavření okna koncept uloží. Samostatná akce Zahodit koncept vyžádá potvrzení a uložený koncept přesune do Koše, odkud půjde obnovit do Konceptů. Čistě lokální, dosud neukládaný koncept po potvrzení odstraní z lokální obnovy. U uloženého konceptu se nejprve sladí rozpracované ukládání. Server pod stejným zámkem jako ukládání a odesílání ověří vlastníka, stav konceptu a jeho revizi, teprve potom jej přesune. Po potvrzeném přesunu se ukončí autosave a odstraní příslušná lokální kopie. Při střetu revizí, nejistém výsledku nebo výpadku zůstane koncept dostupný s možností ověřit stav a akci zopakovat. Otestujeme souběh s ukládáním a odesíláním, obnovení z Koše a dostupnost z klávesnice i na mobilu. Na mobilu se aktivní editor otevře přes celou obrazovku a sbalené koncepty jsou dostupné ze spodní lišty.

Celý pruh sbaleného konceptu otevře příslušnou zprávu v její předchozí velikosti. Maximalizovaný koncept vyplní celé okno, editor využije volnou výšku a akce zůstanou v dolní liště. Sbalené koncepty stejné schránky zůstanou v liště i pod otevřeným konceptem. Kliknutím na jiný koncept se okna přepnou a každé zachová svůj text i velikost. Ověření pokrývá obnovení místa psaní, přepínání mezi koncepty, změnu velikosti jedním kliknutím kamkoli na pruh s předmětem na desktopu a dostupné cíle pro dotyk na úzkém mobilním displeji.

Z barev konfigurace používá Pošta primární odstín pro tlačítka a záhlaví konceptů, akcent pro označené zprávy a teplý odstín pro upozornění. Jemný podklad a neutrální dělicí čáry pomáhají odlišit navigaci, seznam a editor. Pole, aktivní složka a klávesový fokus mají samostatně ověřený kontrast.

- Pro dvě organizace s vlastními doménami, schránkami a aliasy přijmout zprávu, vyhledat ji, rozepsat odpověď a odeslat ji přes SES. Jeden uživatel přepne mezi samostatnými schránkami v jedné organizaci i v další organizaci, kde má členství. Ověřit správného odesílatele, zapnutí, vypnutí, obnovu přístupu a oddělení zpráv, příloh, úloh ve frontě a nastavení obou organizací.
- V desktopovém a mobilním rozložení ověřit více adres v polích Komu, Kopie a Skrytá kopie, automatické uložení a obnovu konceptu, formátování, vložené obrázky a běžné přílohy. Zkontrolovat odpověď všem, přeposlání s přílohami a správu přístupů ke schránkám. Na desktopu ověřit přetažení souborů a klávesové ovládání. Prověřit výpadek sítě, zavření prohlížeče, dva otevřené editory, přerušené nahrávání a dvojité odeslání. Zachytit ověřené obrazovky webmailu s českými ukázkovými daty ve světlém režimu.
- Na skutečně doručených zprávách ověřit zobrazení v Gmailu, Outlooku a Apple Mailu, řazení odpovědí a Skrytou kopii. Simulovat opakované doručení, výpadek při příjmu, nejasný výsledek SES a obnovu dat včetně příloh. Prověřit stabilitu transakční fronty.
- Pro případnou produkční aktivaci ověřit stávající MX trasy, DNS pro SES, doručitelnost a možnost návratu. Funkčnost současného webmailu se posuzuje v prohlížeči. Pozdější integrace do Flutteru použije automatizované kontroly v simulátoru iOS a emulátoru Androidu pro přihlášení, soubory a navigaci z push.
