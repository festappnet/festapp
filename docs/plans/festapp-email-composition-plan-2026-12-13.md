# Společná tvorba e-mailů ve Festappu s pilotem na Absolventském Velehradě

13. 12. 2026 - Samostatný plán k implementaci. Ověření standard kvůli sdílené frontě a rozhodování o příjemcích.

## Výsledek pro pořadatele

Festapp nabídne jednotnou práci s obsahem, vzhledem a náhledem napříč organizacemi. Pořadatel vybírá z předloh podle účelu zprávy. Vidí, co dědí od organizace nebo Unit, co mění jen pro konkrétní akci a co upravuje pouze v jedné rozesílce. První pilot bude Absolventský Velehrad (AV). Sdílený kód patří do main, živé zpřístupnění dalším organizacím vyžaduje samostatné rozhodnutí.

V pilotním newsletteru pořadatel zvolí **Pozvat na Velehrad**, doplní důvod k setkání, čas, místo a veřejný odkaz na přihlášku. Pro samostatnou novinku zvolí **Informovat o programu**. U objednávek zvolí **Poslat pokyny před příjezdem** a zadá, kam přijít, kdy a co mít u sebe. Ve všech třech případech uvidí předmět, náhled na telefonu i počítači, textovou verzi, odesílatele, adresu pro odpověď a konkrétní příjemce. Odeslání vyžaduje samostatné potvrzení.

Tři předlohy používají dvě doručovací cesty. Pozvánky na další ročník, připomínky přihlášek a obecné novinky patří do newsletteru. Informace nutné pro stávající objednávku patří do zpráv objednavatelům. Pokud jde o provozní informaci pro jiné účastníky bez způsobilé objednávky, tato druhá cesta je nepokryje. Nezařazovat je automaticky jinam.

## Z čeho návrh vychází

Rozhodující stav Festappu je `origin/main` na `4714e9393`. Lokální `main` na `ddf80e1ae` je starší a potřebné editory v něm chybějí. Před implementací použít čistý checkout aktuálního main, zachovat cizí rozpracované změny a porovnat dotčené soubory s uvedenou revizí.

### Co konkrétně převzít z Mendelio.net

Zdroj je lokální checkout `../roman_seznamka`, revize `207cea42c`. Ověřený vzor tvoří kód a uložené výstupy. Existence samostatného vizuálního editoru v Mendeliu z těchto zdrojů nevyplývá.

| Skutečný vzor | Použití pro Velehrad |
|---|---|
| `apps/tutoring/src/lib/subjects/inviteRoutes.ts` předává pro `collaboration.subject_invite` jméno vlastníka, název předmětu, odkaz a údaje aplikace. V `supabase/functions/_shared/outbound-email-renderer.ts` je `renderShare` zkontroluje a popíše, kdo koho zve, k čemu a co bude po kliknutí. | Autor vyplní významová pole. U příjemce se nejdřív objeví důvod přijít, pak konkrétní údaje a jedno tlačítko s výsledkem kliknutí. Mendelio má u tohoto sdílení režim `essential`. Pozvánka na AV zachová souhlasy newsletteru. |
| `renderShell` skládá nadpis, oslovení, odstavce, volitelnou akci, dovětek a kontakt. Ze stejného vstupu vytváří předmět, HTML i text. | Předmět má vlastní krátkou formulaci, nadpis nese hlavní sdělení. Stejné údaje ve stejném pořadí ve všech výstupech. |
| `supabase/functions/_shared/email-layout.ts` obsahuje `renderProductEmail`, `renderProductEmailCta`, motiv podle produktu, šířku 680 px, horní barevnou linku 5 px, nadpis Georgia 30 px, text 15 px s řádkováním 1,68 a mobilní úpravu do 520 px. | Převzít typografii, rytmus, klidné pozadí, výrazné tlačítko a střídmou patičku. Použít vlastní identitu AV. Zachovat čitelnost bez obrázků, stínu, zaoblení i podpory mediálních dotazů. |
| `supabase/functions/send-tutoring-email/materials-ready.ts` a `scripts/generate-materials-ready-email-previews.ts` vytvářejí ukázky `docs/previews/materials-ready-email/email-cs.{html,txt}`. Příjemce pozná stav, navazující krok a jeho smysl. | U pokynů nejprve uvést potřebný krok, pak podrobnosti a kontakt. Stejným způsobem generovat kontrolní dvojice HTML a text se smyšlenými údaji. Nepřebírat jejich tokeny, odkazy ani rozesílací infrastrukturu. |

### Stávající cesty ve Festappu

- `lib/components/newsletter/newsletter_navigation.dart` vede i z akce do kampaní Unit. `newsletter_dialog.dart` a `supabase/functions/newsletter/index.ts` provádějí uložení, náhled, test a potvrzení. `_shared/newsletterEmail.ts` vlastní `normalizeNewsletterDraft` a `renderNewsletter`, rozložení classic, featured a gallery, obrázky, akci, text a odhlášení. `database/functions/newsletter/{commands,policy,delivery}.sql` řeší ověření, revize, výběr, běhy a kontrolu při doručení. Starší kampaň může mít kontext akce. U nové kampaně Unit se `occasionTitle` může vyhodnotit jako název Unit. Zdroje kontaktů neurčují ročník, na který se zve.
- `lib/components/eshop/views/buyer_email_dialog.dart` kontroluje `ordersBuyerEmailSend`. `supabase/functions/buyer-email/handler.ts` má výslovný seznam klíčů, kontrolu účelu, výběru a maxima 500 potvrzených adres. `_shared/buyerEmail.ts` umí `bodyFormat=template`, zakazuje autorské URL a rozlišuje starší nadpis. `database/functions/buyer_email/{audience,commands,delivery}.sql` vyhodnocují objednávky, úhrady, stav vstupenek a platnost záměru.
- `supabase/functions/_shared/emailRenderer.ts` čte uzamčený kontext a šifrovaný obsah. Pro `newsletter` už předává také text. U `buyer_notice` nyní předává HTML bez samostatného `text`. `webmail` má vlastní kontext a `apps/webmail/src/Composer.tsx` slouží korespondenci. Všechny cesty sdílejí `public.email_messages` a jediného odesílajícího workera `process-email-queue`.

## Společná architektura a hranice odpovědnosti

1. **Zdroj vzhledu a obsahu.** Podle `lib/components/email_templates/README.md` se `email_templates` (předmět a obsah) a `email_wrappers` (vzhled s místem `{{content}}`) řeší nezávisle v pořadí akce, Unit, organizace. Zachovat SQL autoritu z `database/functions/others/email_template_commands.sql`. Katalog číst přes `get_email_template_catalog`, uložený syntetický náhled přes `get_email_template_preview_context`, odeslání přes stávající resolver dané rodiny. Příkazy `manage_email_template` a `manage_email_banner` nadále kontrolují očekávanou verzi a vracejí potvrzení operace. Obnovení dědičnosti nesmí smazat jiný rozsah. Kampaně ponechat ve vlastních konceptech. Jejich tlačítka se neukládají do globálních šablon.
2. **Profil značky.** Navržený `EmailBrandProfile` je odvozená projekce platného wrapperu, banneru, identity, jazyka a tónu. Typografii, mezery, barevné role a šířku definovat společně v kontraktu. Vlastní barvy použít jen z ověřených strukturovaných údajů. Pokud chybějí, použít přístupný motiv Festappu s děděným bannerem. Neparsovat CSS uloženého HTML, nezavádět další tabulku značek. V editoru zobrazit zvlášť zdroj vzhledu a zdroj obsahu podle serverového kontextu. Při změně identity nebo wrapperu znovu načíst náhled. Volba značky nikdy nemění oprávnění odesílatele.
3. **Typovaná skladba.** V `packages/festapp_contracts/` popsat přípustné bloky, jejich kardinalitu, pořadí a povolené proměnné podle rodiny. Předlohy jsou pojmenované sestavy s pravidly, nikoli libovolné HTML. Sdílet nadpis, oslovení, odstavec, seznam údajů s popiskem, obrázek s alternativou, výzvu k akci, poznámku a patičku. Autor dodává jen povolená data. Citlivé odkazy, platební údaje, odhlášení a patičku vkládá příslušná doména. U každé předlohy musí plně fungovat varianta bez fotografie. Přidání další organizace nesmí vyžadovat kopii rendereru nebo větev podle ID v kódu rozesílky.
4. **Jeden výklad dat.** V `packages/festapp_core/lib/src/email_templates/` použít typované modely a stávající `email_template_rules.dart`, `email_variables.dart` a `email_preview.dart`. Autoritativní HTML a text pro nové sestavy skládá Edge ze stejného normalizovaného vstupu v náhledu i workeru. `emailTemplateComposition.ts` nadále vlastní nahrazení proměnných na serveru. Lokální Dart náhled uložených šablon je samostatná implementace. Shodu vynucují společné případy `packages/festapp_contracts/email-composition-cases.json`, `email_composition_contract_test.dart` a `emailVariables_test.ts`. Vedle nich doplnit případy bloků pro různé profily a účely. Oddělit escapovaný text, schválenou URL a důvěryhodný fragment vytvořený doménou. Nikdy nedovolit autorovi označit hodnotu za důvěryhodné HTML.
5. **Rozhraní v aplikaci.** Společný výběr předlohy, pole, počet znaků, náhled, ukázka patičky a informace o dědičnosti jsou sdílené komponenty. Každý hostitelský editor dodá pouze povolené sestavy a své příkazy. Zpráva v Poště zůstává korespondencí s vlastním vláknem, účtem a přílohami. Převzít může bezpečné zobrazení náhledu, pokud se nezmění citace, podpis ani oprávnění. Připojení Pošty k seznamům kampaní je mimo rozsah.

## Návrh obsahu pilotu

Následující ukázky jsou fiktivní redakční vzorky. Žádné datum, místo, přihlášku ani dostupnost z nich nepředvyplňovat do živých konceptů.

**Pozvánka** - předmět „Sejdeme se v září na Velehradě?“ První věta v náhledu schránky „Přijeďte na víkend s lidmi, se kterými jste se potkávali při studiu.“

> **Po letech zase u jednoho stolu**
>
> Dobrý den,
>
> v pátek začneme společnou večeří. V sobotu bude čas na rozhovory v malých skupinách i na procházku po okolí.
>
> 17.-19. září 2027 · Velehrad, nádvoří před bazilikou
>
> V přihlášce si můžete vybrat ubytování a stravu.
>
> **Přihlásit se na Velehrad**

**Obecná informace pro odběratele** - předmět „Co bude letos na Velehradě jinak“. Shrnutí „Sobotní program jsme rozdělili do dvou kratších setkání.“

> **Více času na rozhovory**
>
> Dobrý den,
>
> po společném úvodu si vyberete jednu ze tří menších skupin. Po obědě necháváme dvě hodiny volné pro setkání s přáteli.
>
> **Prohlédnout program**

V samostatné novince je první změna a její dopad. Datum a místo se zobrazí jen tam, kde pomáhají. Bez dalšího kroku se tlačítko zcela vynechá. Patička obsahuje pořadatele, kontakt, informace o soukromí a odhlášení stejně jako pozvánka.

**Pokyny** - předmět „Příjezd na Velehrad - kde si vyzvednete klíče“. První věta „V pátek od 17 do 20 hodin vás čekáme u hlavního vchodu.“

> **Nejdřív se zastavte u registrace**
>
> Dobrý den,
>
> u hlavního vchodu nám řekněte jméno z přihlášky. Dostanete klíč od pokoje a program víkendu.
>
> Přijedete po 20. hodině? Odpovězte nám prosím na tento e-mail a domluvíme předání klíče.

Poslední větu použít jen při ověřeném příjmu odpovědí. Oslovení obslouží stávající `greeting` a tón Unit. Jméno nehádáme z adresy. Pokyny musí samy stačit i bez kliknutí.

## Realizační kroky a podmínky dokončení

### 0. Zajistit shodu napříč platformou

Vyjít z výše uvedených vlastníků. Před novými spotřebiteli zaznamenat původní výstupy stávajících rodin jako syntetická data. Zavést společný kontrakt, mapování profilu a sdílené komponenty bez změny rozesílky. Zahrnout dvě organizace s rozdílným motivem, děděný i vlastní banner, různé zdroje šablony a wrapperu, reset, konflikt revizí, nepovolený kód a odepřený náhled. Syntetický kontext nesmí vytvářet objednávky, nabídky, přístupové tokeny ani zprávy.

**Výstup** - oba jazyky projdou společné případy, cizí kontext se nezobrazí po přepnutí účtu, původní objednávkové a čekací e-maily jsou nezměněné. Žádné převody produkčních dat.

### 1. Uzavřít datový tvar a hranici autorství

- Přidat volitelný objekt `composition` do `NewsletterDraft` a `BuyerDraft`. Jediný společný modul `supabase/functions/_shared/emailCompositionBlocks.ts` ověří prosté řetězce `heading` (100 znaků), `summary` (140), `when` (100), `where` (160) a volitelné `note` (300). Pro newsletter rozlišit `invitation` a `information`, pro zprávu objednavatelům povolit pouze `arrival`. U obecné informace jsou čas i místo volitelné a chybějící údaje nevytvoří prázdný blok. Předmět, hlavní odstavec, akce a obrázek zůstávají výhradně v původních polích. Účel určuje endpoint. Klient nemůže přepnout doručovací režim uvnitř návrhu.
- Pro pozvánku požadovat jednu veřejnou HTTPS akci na schválenou přihlášku, bez osobních tokenů, přihlašovacích údajů a přesměrování na cizí cíl. Použít uložený veřejný odkaz vybraného formuláře AV, ruční odkaz mimo schválené cíle odmítnout. Před implementací vyhledat vlastníka veřejné URL podle `forms.link` a použít jeho existující pravidla. Nejvýše jedna volitelná fotografie s popisem přes featured a stávající kontrolu vlastnictví v SQL. Bez fotografie classic. U informací umožnit nejvýše jednu obdobně ověřenou akci na veřejný program akce a stejná pravidla pro fotografii. U pokynů zakázat akci a obrázek, aplikovat `supportedBuyerContent` i na všechna nová pole. Bez vlastního HTML, CSS, dalších proměnných a řídicích znaků. Zachovat původní limity celého požadavku, předmětu a těla včetně nových polí.
- Rozšířit seznam klíčů v handleru objednávek, normalizovat před výpočtem `contentHash` a šifrováním. Zakázat neznámé klíče v objektu. Neukládat druhé HTML, adresy ani cílovou skupinu do předlohy. Změna kteréhokoli pole zneplatní náhled. Při editaci strukturované kampaně starým klientem odmítnout neúplné uložení s výzvou k aktualizaci. Ověřit uloženou revizi i při zaslaném layoutu. Zachovat dosavadní slučování starých návrhů.
- Předpokladem je uložení uvnitř existujícího šifrovaného obsahu bez změny schématu. Ověřit limity obálky a obnovu pomocí save/get. Pokud ověření vlastnictví cílového formuláře vyžaduje nové SQL, přidat před klientem pouze čtecí, autorizované rozšíření katalogu a kontrolu stejné uložené URL na serveru. Kanonické SQL, dopředná migrace a test cizí Unit musí předcházet jeho použití. Při chybě ověření nelze potvrdit.
- **Výstup** - kontraktní testy v `canonicalEmail_test.ts` a `buyer-email/handler_test.ts` prokážou stabilní round-trip, změnu hashe, odmítnutí zakázaného obsahu a nezměněný průchod starých návrhů.

### 2. Složit věrný náhled i skutečnou zprávu

- Společný modul sestaví pořadí shrnutí v náhledu schránky, nadpis, oslovení, úvod, kdy a kde, poznámka. Shrnutí zahrnout i do viditelného obsahu a textu bez zdvojení. HTML escapovat po jednotlivých hodnotách. Samotné tlačítko, pravidla měření, ověřený kontakt, odhlášení a zásady soukromí zůstanou v příslušném rendereru. Bez duplicitního `buyerNoticeHeading`, banneru, wrapperu a patičky.
- Použít fluidní šířku do 680 px, systémové písmo pro tělo, serif pro nadpis, vnitřní okraj 32 px na počítači a 20 px na mobilu. Základní styly vložit přímo do prvků. Zkontrolovat existující děděný wrapper, přednost má jeho značka a barvy. Při chybějících aktivech stačí textový název pořadatele a barevná linka. Chybějící logo nebrání čtení. Pro AV nevkládat další značku do globální šablony.
- Doplnit `text` z `renderBuyerEmail` do nově složené větve `buyer_notice` v `emailRenderer.ts`. Zachovat stávající pole odpovědi. Ověřit skutečnou serializaci přes adaptér SES s lokální náhradou transportu. Kontrola musí zachytit i vypuštěnou část text/plain. Starší obsah nechat projít původní větví.
- **Výstup** - ze syntetických dat vygenerovat všechny tři dvojice HTML a text. Při šířkách 320, 390 a 680 px se čtou i dlouhé názvy a vypnuté obrázky. Zkontrolovat světlé i tmavé zobrazení, snímky pořizovat pouze světlé. Mezi náhledem a výstupem fronty povolit pouze doložené rozdíly testovací značky, adresáta, odhlášení a povoleného měření.

### 3. Zpřístupnit předlohy v obou editorech

- Sdílený Flutter formulář v `lib/components/email_templates/` připojit do obou dialogů. Předlohy lokalizovat obecně. V prvním pilotu je zpřístupnit konfigurací pouze v ověřeném kontextu organizace 8. Nepředvyplňovat značku AV do sdílených textů. Katalog povolených sestav vydá server podle existujícího kontextu a stejné rozhodnutí ověří při zápisu, včetně přímých volání. Pokud stávající konfigurace neumí vymezit pilot, doplnit ji před zápisem do příslušného serverového katalogu přes dopřednou migraci, bez globální výchozí aktivace. U dříve přijatých dávek musí zůstat dostupné čtení. Toto rozhodnutí zapojit už v kroku 1 před zpřístupněním příkazů. Při přepnutí organizace zrušit rozepsaný výběr a ignorovat opožděné odpovědi. Žádná kopie adres, platných tokenů ani dříve vybraného publika. Změna předlohy vyžaduje potvrzení před nahrazením práce. Návrat k běžné editaci nabídnout založením nového konceptu.
- Převzít uložený název, termín a místo pouze z výslovně vybrané akce dostupné v dané Unit. Termín formátovat v její zóně. U pozvánky oddělit cílovou akci od zdrojových formulářů kontaktů. Chybějící data ponechat k doplnění. Při změně cíle zneplatnit starou akci tlačítka. U pokynů použít okamžitý pracovní koncept jako dnes.
- Ukázat vrácený HTML náhled i prostý text, konkrétní adresy From a Reply-To, výsledek výběru adres a oddělené akce pro test a potvrzení. Přepočítat po každé změně. Chránit rozpracovanou práci při zavření. Nezasílat z náhledu. Přidat překlady do `assets/translations/`, upravit `automation/release/help/objednavky.html`, anglickou a slovenskou verzi a související odkazy v nápovědě formulářů. Ukázky lokalizovat celé.
- **Výstup** - `test/components/eshop/buyer_email_cases.dart` prokáže obě cesty, návrat ke konceptu newsletteru, zachování starých návrhů, ztrátu oprávnění, zamítnutí neaktuální odpovědi, žádný automatický test ani odeslání a nezměněnou nabídku mimo AV.

### 4. Prokázat hranice rozesílky a bezpečný návrat

- Zachovat `newsletter_authority_internal`, přihlášení k odběru, povolené externí kontakty, potlačení, odhlášení, jedinečnost příjemce, `previewKey`, masku výjimek, revizi, `requestId`, stop a historii. Nepřidávat sledování. Prověřit existující podmínky `activityAllowed`, bezpečného odkazu a wrapperu. U testu a pokynů měření zůstane vypnuté.
- U pokynů zachovat `previewId`, vyloučené příjemce, potvrzení `operational`, ověření účelu pořadatelem a způsobilost těsně před odesláním. V obou cestách otestovat změnu oprávnění, kontaktu, odhlášení či storno mezi kroky, dvojklik, souběžnou úpravu, výpadek po potvrzení, pauzu a kvóty. Nejasný výsledek ověřit přes status se stejnou identitou požadavku. Nevytvářet novou dávku.
- **Výstup** - v lokálním prostředí bez skutečného poskytovatele prokázat nanejvýš jednu zprávu na způsobilou adresu a záměr a žádnou na vyloučenou adresu. Ověřit také nezměněnou běžnou korespondenci, automatické e-maily a původní rozložení. Nepřidávat druhou frontu, nový typ zprávy, triggery ani druhý editor v Poště.

### 5. Připojit stávající systémové šablony po jednotlivých rodinách

- Ve správě šablon použít stejnou indikaci původu, náhled a sdílenou prezentaci obsahu. Zachovat viditelnost podle `get_all_email_templates`. Editor převzatých HTML šablon nesmí převádět starý obsah na ztrátový seznam bloků. Existující kódy a příkazy ponechat podporovaným klientům. Změnu banneru otestovat odděleně od změny zprávy.
- V `orderEmailPresentation.ts` napojit společnou prezentaci nadpisu, údajů a akce skrze adaptér dostávající hotová doménová data. Zachovat `balanceReasoning` ze `database/seeds/order_symbol_email_defaults.sql`, nezaplacenou částku, zálohy, bezplatné objednávky, symboly, přílohy a již vydaný odkaz na přehled. Neměnit seed ani jeho místní přepsání. Staré výstupy musí mít stejnou věcnou strukturu, částky a cíle.
- Až po shodě objednávek připojit stejná prezentační pravidla v `waitlistEmailRenderer.ts`. Doména rozhoduje o místech, expiraci, opakovaném vykreslení po částečném přijetí a chráněném odkazu bez měření. Editor používá syntetické hodnoty. Nepřenášet odkaz do historie, protokolů ani sdílených vzorků.
- **Výstup** - po každé rodině ověřit shodu výstupů v příslušných testech a odstranit jen nahrazené lokální pomocné funkce pro prezentaci po kontrole volajících. Staré uložené HTML, podpora přijatých dávek, resolver dědičnosti, interní zprávy, Auth, účty a Pošta zůstanou ve svých hranicích. Při rozdílu zastavit zapojení dané rodiny před zveřejněním, opravit adaptér a zopakovat dotčené případy. Žádná plošná změna vzhledu již nasazených zpráv.

## Ověření a provozní pořadí

Spustit podle aktuálních vstupů `automation/ci/checks.json` v izolovaném vývojovém prostředí. U souborových a síťových oprávnění Deno použít pouze izolované testovací služby a testovací prostředí bez přístupu k produkci. Pro Flutter nejdřív ověřit volný slot na celém stroji. Interaktivní kontrolu prohlížeče svěřit podle pravidel repozitáře modelu Terra. Testy doplnit o chování a strukturu, neporovnávat doslovné překlady.

České příklady HTML a textu lze vytvořit přímo z produkčních funkcí vykreslení se syntetickými údaji. Cílový adresář patří do lokálního výstupu.

```sh
deno run --frozen --lock=supabase/functions/deno.lock \
  --allow-env=DEFAULT_EMAIL,EMAIL_PAYLOAD_KEY \
  --allow-write=/tmp/festapp-email-composition-examples \
  automation/email-delivery/render-composition-examples.ts \
  /tmp/festapp-email-composition-examples
```

```sh
(cd packages/festapp_core && fvm dart test test/email_templates/email_composition_contract_test.dart test/email_templates/email_preview_context_test.dart)
deno test --frozen --lock=supabase/functions/deno.lock --allow-read --allow-env --allow-net supabase/functions/_shared/emailVariables_test.ts supabase/functions/_shared/orderEmailPresentation_test.ts supabase/functions/_shared/waitlistEmailRenderer_test.ts
deno test --frozen --lock=supabase/functions/deno.lock --allow-env=EMAIL_PAYLOAD_KEY,DEFAULT_EMAIL supabase/functions/_shared/canonicalEmail_test.ts supabase/functions/buyer-email/handler_test.ts
deno check --frozen --lock=supabase/functions/deno.lock supabase/functions/newsletter/index.ts supabase/functions/buyer-email/index.ts supabase/functions/process-email-queue/index.ts
fvm flutter test --no-pub --concurrency=1 test/components/eshop/buyer_email_cases.dart
node web_client/scripts/run_db_tests.js --group seat-delivery-email
node automation/email-delivery/buyer-email-concurrency.mjs
python3 automation/ci/run.py inventory
```

**Aktivace pilotu a odesílatel.** Po nasazení kompatibilní verze správce provozu povolí pro vybranou organizaci strukturované předlohy nastavením `organizations.data.EMAIL_COMPOSITION_ENABLED` na JSON boolean `true`. Výchozí stav je vypnuto. Pořadatel potvrdí obsluhovanou adresu a odpovědnou osobu. Kandidáty k ověření jsou `info@absolventskyvelehrad.cz` a `tym.propagace@absolventskyvelehrad.cz`. Ověření doručení odpovědí a oprávnění posílat newsletter probíhají zvlášť. Pro newsletter rozhoduje `newsletter_render_snapshot_internal` o výchozí adrese nebo ověřeném aktivním odesílateli stejné Unit s `allow_newsletter`. U pokynů je odesílatelem Festapp s `DEFAULT_EMAIL`. Reply-To u obou vychází z `contactEmail` ověřené identity Unit. Pokud se liší od zamýšlené adresy, pilot počká na rozhodnutí správce.

**Teprve po zvláštní autorizaci** provést případné SQL rozšíření, nasadit zpětně kompatibilní čtečku a worker před editorem, dodržet brány main a vybraného tenantu a pravidla bezpečného restartu Functions v `docs/architecture/ai_context.md`. Poté pilot pouze na vlastních schválených testovacích adresách. Prověřit doručené MIME, skutečné hlavičky, odkaz, čitelnost v Gmailu, Apple Mailu a Outlooku, přijetí odpovědi pověřenou osobou a historii zpráv. Test bez živého odhlašovacího tokenu nedokládá funkční odhlášení. Ověřit jej na odděleném syntetickém publiku v autorizovaném prostředí. Hromadné odeslání potřebuje vlastní potvrzení obsahu a konkrétních příjemců.

**Návrat a zachování dat.** Při regresi skrýt nové volby, zastavit dotčenou kampaň dostupnou akcí, ponechat kompatibilní čtení uložených návrhů i běžících dávek. Nevracet worker, který by vypustil obsah nových polí. Dokončené zprávy nelze vzít zpět. Žádné odstranění původních cest, přepis kampaní, změna DNS, účtů, příjmu, práv ani import historie nejsou součástí plánu.

Za lokálně hotové se považují tři předlohy, sdílené komponenty a zapojené adaptéry objednávek i čekací listiny s prokázanou shodou výstupů, funkční ochranou příjemců, přeloženou nápovědou a výsledky cílených kontrol. Odděleně uvést stav volby schránky, nasazení a pilotu. Úspěch pozvánky posoudit podle dokončených přihlášek, pokud je lze spolehlivě přiřadit. Bez takové vazby vykázat doručení a přihlášky odděleně.
