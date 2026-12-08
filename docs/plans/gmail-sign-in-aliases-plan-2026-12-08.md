# Přihlášení do Festapp s tečkou i bez tečky v Gmailu

Datum 2026-12-08 · Plán k implementaci · Ověření standard

## Výsledek

Člověk s jediným odpovídajícím účtem ve Festapp se ve stejné organizaci dostane
ke stejnému UUID, ať běžnou adresu `@gmail.com` zadá s tečkami nebo bez nich.
Platí to pro heslo, kód, obnovu hesla a vyhledání účtu při přihlášení přes
Google. Nová veřejná registrace pod druhou variantou nevytvoří další účet.
Zapnutí pravidla zachová existující účty a jejich oprávnění.

### Výchozí stav

- Implementační základ je autoritativní `main` na `14c91f30a`. Od původní
  reference přibyla tenantová validace reset tokenu a jeho atomická spotřeba.
  Kritérium obnovy zahrnuje i dokončení stávajícím tokenem ve správném tenantu.
- `lib/components/users/README.md` popisuje přihlašovací
  `user_info.email_readonly`, samostatnou doručovací adresu a úmyslně oddělené
  účty s `+N`. `database/functions/users/existing_user_session.sql` vyžaduje
  shodu přihlašovací adresy s interní adresou GoTrue vytvořenou funkcí
  `format_auth_email`.
- `AuthService.login` v Dart a JS i CLI v
  `tools/festapp/src/auth/session.mjs` volají stejný Supabase password grant
  s adresou ve tvaru `<organizace>+<adresa>`. Flutter zkouší nejdřív výměnu
  šestimístného kódu. `automation/hetzner-supabase/auth-ingress/` obsahuje
  loopback Auth bránu, chráněné volání SQL přes PostgREST a Caddy render,
  který umí přesměrovat veřejné `/auth/v1/*` na tuto bránu. Repozitář
  dokládá lokální kvalifikaci této trasy. Její aktuální produkční zapojení
  je samostatný bod ověření.
- `consume_sign_in_code_v1` hledá účet přesně a počítá pokusy na řádku daného
  uživatele. `send-reset-password-link` hledá přes `ilike` a účtuje pokusy
  podle zadané adresy. Google má už navázanou identitu dle vydavatele a
  předmětu tokenu a vedle ní vyhledání podle adresy v
  `google_auth_resolve_account_v1` a kontrolu registrace ve stavech
  `claim` a `register` v `google_auth_transition_v1`.
- Veřejná registrace jde z `register` přes frontu do
  `create_user_from_registration`. `create_user_in_organization_with_data_pure`
  a Google registrace používají transakční zámek `user-sign-in-email:<org>`.
  Import vstupenek a CSV mají vlastní tok pro sdílené schránky.
- „Access denied“ ve vlákně s Antonínem se objevilo po otevření odkazu z již
  přihlášeného prostředí. `OccasionAdministrationBoundary` zobrazuje tutéž
  hlášku při zamítnutí přístupu do administrace. Příčina incidentu ani stav
  Antonínova účtu nebyly ověřeny v produkci.

## Pravidlo a vlastnictví

1. Preferovat přesnou shodu po stávajícím ořezu a převodu na malá písmena.
   Více přesných kandidátů je nejednoznačnost. Pokud přesná shoda chybí,
   použít povolené pravidlo pouze při jediném kandidátovi ve stejné organizaci.
   Při dvou možnostech fungují jejich přesné adresy dál. Třetí varianta
   nesmí vybrat žádnou z nich. Neplatný, pozastavený či neúplný přesný účet
   nikdy nezpůsobí přepnutí na jiný účet. Do kontroly před přesměrováním
   zahrnout i obsazenou přesnou interní Auth adresu bez profilu a počítat
   kandidáty před filtrováním podle způsobilosti k přihlášení.
2. Pravidlo `ignore_local_dots` má výchozí stav pro doménu a volitelný stav
   jednotlivé organizace. Organizace bez výjimky použijí společný výchozí stav,
   včetně nově vytvořených. Před nasazením a ověřením je výchozí stav vypnutý.
   První povolená doména je výhradně `gmail.com`. Adresy s `+`, firemní
   domény Google Workspace a `googlemail.com` se porovnávají přesně.
   [Pravidla Gmailu](https://support.google.com/mail/answer/7436150)
3. Vlastníkem je jeden privátní SQL resolver v `database/functions/users/`.
   Vrací přesnou shodu, jedinou aliasovou shodu, nejednoznačnost, rezervovanou
   nekonzistentní Auth identitu nebo absenci shody. Obsaditelnost nového
   účtu vychází přímo z jeho výsledku. Jakákoli shoda nebo rezervace blokuje
   založení pod předloženou adresou. UUID, uloženou adresu a podklad pro
   kvótu dostane pouze důvěryhodný volající. Resolver pracuje s
   `email_readonly` v organizaci a interními Auth rezervacemi. Objednávky,
   doručovací adresy, hledání kontaktů a shoda jmen nejsou důkaz identity.
   Výběr kandidáta a ověření oprávnění zůstávají různé operace. Heslo, kód,
   obnova, Google a granty přístupu rozhodnou podle svého stávajícího důkazu
   a už jednou vybraného UUID.
4. V modulu resolveru existuje právě jedna implementace tvorby klíče pro
   pravidlo a právě jedno místo, které vyhodnocuje zapnutí pravidla a
   vybírá kandidáta. Databázový index používá stejnou funkci pro klíč.
   Go, TypeScript, Dart, web, CLI a importy podle této politiky samy
   adresy neskládají ani neodstraňují tečky. Hraniční RPC současných
   služeb mohou překládat výsledek pro své API a identifikovat formát
   požadavku. Pro blokaci založení a účtování kvót převezmou výsledek
   téhož resolveru. Přidání podporované domény existujícím pravidlem
   vyžaduje změnu konfigurace, bez úpravy konzumentů.

## 1. Databázové pravidlo a vyhledání účtu

- Přidat konfigurační tabulku s unikátní dvojicí organizace/doména,
  explicitním pravidlem a stavem. Zápis pouze pro autorizovaný provoz,
  aplikace čte přes interní SQL. Použít standardní RLS, ACL, definovaný
  `search_path` a evidenci v bezpečnostních manifestech. DB migrace
  nasaditelná s dosavadními závislostmi, pravidlo při nasazení vypnuté.
- Použít čistou neměnnou SQL funkci pro porovnávací klíč a neunikátní
  index nad organizací a klíčem. První pravidlo přijímá v lokální části
  ASCII písmena a číslice v neprázdných segmentech oddělených tečkami.
  Prázdné segmenty, `+`, Unicode tečky, více znaků `@`,
  wildcardy, koncová tečka domény a subdomény nesmí získat aliasovou shodu.
  Rozdíl mezi validací kandidáta a dosavadní přesnou shodou zachovat i pro
  historické vstupy. Konfigurační přepínač vyhodnotit až při hledání, takže jeho
  změna nevyžaduje přepočet indexu. Ověřit plán dotazu na reprezentativních
  datech a zvolit postup vytvoření indexu s omezením blokace zápisů.
  Stávající přesný index a uložené adresy zůstanou zdrojem identity.
- Přidat cílený DB test pro obě podoby adresy, lokální část s více tečkami,
  vypnuté pravidlo, podvrženou příponu domény, `+`, jinou organizaci,
  přesnou prioritu a kolize. Prokázat zamítnutí volání veřejnými rolemi.
  Výstupem je jednoznačný interní kontrakt bez odkrytí existence účtu.

## 2. Spotřebitelé pravidla

- **Heslo.** Rozšířit `protectPublicAuth` v existující Auth bráně pro
  `POST /auth/v1/token?grant_type=password`. Převzít jen e-mailový grant
  s jednoznačně parsovatelnou Festapp adresou. Rozdělit pouze první
  organizační prefix a ověřit jeho kanonický tvar. Zbytek adresy včetně
  případného `+` patří uživateli. Pro dohledání předat do chráněného RPC
  organizaci a adresu bez prefixu, nikdy heslo. Před jediným voláním
  GoTrue přepsat pouze hodnotu `email` při jediné ověřené aliasové shodě.
  Při vypnutém pravidlu, kolizi či neúspěšném lookupu může GoTrue ověřit
  pouze původně zadanou přesnou adresu. Timeout SQL tak vypne shodu přes
  tečky pro daný pokus a zachová dostupnost přesného loginu. Ve chvíli,
  kdy je žádost přepsaná, už se nezkouší další adresa. U úspěšné přepsané
  žádosti ověřit UUID v odpovědi GoTrue před předáním tokenů, aby souběžná
  změna Auth účtu nemohla vydat relaci jiného uživatele.
- **Hranice Auth brány.** Stejná cesta pro současný Flutter, web i CLI,
  bez dalšího veřejného endpointu ani klientské normalizace. Zachovat
  požadavky a odpovědi SDK včetně CAPTCHA, CORS, MFA, kódů chyb,
  rate-limit hlaviček, ověření hesla a vydání relace v GoTrue. Nemanipulovat
  s grantem refresh tokenu, telefonem, passkeys ani OTP. Testovat přesný
  dispatch stejné cesty jako GoTrue včetně trailing slash, duplicitního
  query/JSON klíče, limitu těla a nesprávného HTTP formátu při zapnuté
  politice. Prokázat, že nedojde k přepisu jiného typu požadavku ani k
  úniku hesel, tokenů nebo uložených adres do diagnostiky. Zachovat
  GoTrue hook kvótovaný podle UUID a v bráně pokrýt i kapacitu volání
  lookupu pro adresy bez kandidáta. Ověřit trasu Caddy → brána → Envoy →
  GoTrue, včetně účinného přepsání `X-Festapp-Client-IP` na důvěryhodném
  vstupu a zachování zdroje v GoTrue.
- **Šestimístný kód a obnova.** Vyměnit lookup v
  `consume_sign_in_code_v1` a `send-reset-password-link`, v druhém
  odebrat původní `ilike`. Kód je nadále vázán a spotřebován na stejném
  UUID a pod stejným zámkem. Obnova stále doručuje na uložený
  `get_user_delivery_email` a používá dosavadní frontu. Pro rozpoznaný účet
  účtovat reset limit podle uložené adresy, aby obě varianty sdílely rozpočet
  a existující čítač. Existující deduplikace ve frontě dle UUID musí sloučit
  souběžné žádosti přes oba zápisy, aby token z první zprávy platil dál.
  Neznámé vstupy mají limit na zdroj a stejný klíč pro ekvivalentní zápisy
  z téhož SQL pravidla, bez veřejného odlišení výsledku.
- **Google.** Zachovat již svázané přihlášení dle vydavatele a předmětu
  tokenu. Použít lookup v proof a v rozhodování mezi existujícím účtem
  a registrací v obou stavech `claim` a `register`. Jediná aliasová
  shoda ani důkaz vlastní schránky nenahradí dosavadní důkaz účtu a MFA.
  Při kolizi zamezit nové registraci a zachovat cestu pro prokázání
  konkrétního existujícího účtu. Identitu určuje existující prokázaný subjekt
  nebo explicitní důkaz účtu. Proof limit má použít společný rozpočet pro
  adresní varianty. Testovat také starý Google handoff vytvořený před
  zapnutím pravidla a přepnutí mezi `claim` a finálním zápisem.

Výstupem je jedna implementace rozhodování o aliasu a jediný veřejný
heslový endpoint. GoTrue zůstává autoritou hesla. Všechny klientské verze
na kanonické trase získají podporu teček současně, bez změny SDK kontraktu.
Lokální či chráněný interní přístup přímo na GoTrue slouží dál provozním
účelům a musí zůstat mimo veřejnou trasu.

## 3. Zápisy účtů a kompatibilita

- Veřejné registrace e-mailem a Googlem rozhodnou pod stávajícím zámkem
  organizace. Shoda včetně nejednoznačnosti znamená existující účet k
  přihlášení, bez vytvoření druhého profilu, jednotky nebo registračního
  e-mailu. Nahradit předběžnou přímou kontrolu v `register/index.ts`
  výsledkem autoritativního zápisu. Kolizi převést na stávající 409
  aplikačního kontraktu, bez UUID nebo adresy nalezeného účtu.
  `enqueue_account_email` vrátí konflikt bez e-mailového záměru.
  Zachovat deduplikaci již přijatého požadavku podle původního klíče.
  Klíč doručovacího příkazu neskládat z aliasu, protože nalezený účet
  sám o sobě nedokazuje oprávnění k replayi jeho příkazu.
- Transakční guard ve `create_user_in_organization_with_data_pure`
  používá stejný resolver pod zámkem organizace. Každý zapisovač,
  který jej obchází, musí být prokazatelně omezen na jiný typ identity
  nebo výslovně použít tentýž guard. Pro `update_user` a CSV doplnit
  kontrolu u přímého doplnění profilu k historickému Auth účtu, zachovat
  jeho přesnou vazbu a změnu případné anomálie nechat na obsluze.
  Companion používá syntetickou adresu s příponou za doménou, která
  spadá mimo aliasové pravidlo. Ověřit to testem na jméno s tečkou.
  Prověřit zbývající produkční zápisy proti
  `automation/hetzner-supabase/merge/write-authority-inventory.mjs`.
- `access_management.sql`, `access_invitations.sql` a
  `create_reception_user_v1` jsou spotřebitelé pravidla pro detekci
  kolize. Přesná existující identita se chová podle dosavadního
  oprávnění. Při pouhé aliasové shodě vyžádat explicitní výběr UUID
  oprávněným správcem nebo výslovné založení samostatného účtu v toku,
  který to už podporuje. Pozvánku připnutou na UUID ponechat připnutou.
  Starší čekající pozvánka bez UUID se při aliasové shodě nesmí tiše
  přepsat na nalezené UUID ani založit druhého člověka. Vrátit stav
  vyžadující nové vystavení správcem. Zachovat stávající pořadí zámků
  `lock_member_access_internal_v1`, původní scope, token, kontrolu
  příjemce a autorizaci zvoucího. Ověřit role, preview, přijetí
  a souběh s odebráním přístupu.
- Při importu vstupenek zachovat existující vazby přes UUID a obsluhu
  přesné shody. Když neexistuje vazba na stejného člověka a alias je
  obsazený, samostatný import využije `allocate_user_sign_in_email`.
  Alokátor zkouší původní adresu přes tentýž guard, další `+N` přes
  přesnou obsaditelnost, a dál uchovává doručovací vstup. CSV už posílá
  předem přidělené adresy mezi náhledem a zápisem. Zápis případný nově
  obsazený alias odmítne jako konflikt náhledu. Přidělit jiný `+N`
  až v novém náhledu s oporou o stejný serverový resolver, při retry
  zachovat identitu dříve přijaté dávky. Žádné násobné přidělení ani
  automatické propojení účastníka jen podle aliasu.
- Před zapnutím doložit, že produkční `/signup`, OTP auto-signup ani
  přímá změna adresy v GoTrue nemohou vytvořit či přesunout přihlašovací
  identitu mimo guard. V `public.go` je dnes `PUT /user` krytý obecnou
  kontrolou assurance, ne kontrolou pole e-mailu. V podporovaných
  klientech nebyl nalezen zapisovač kanonické přihlašovací adresy.
  Ověřit konfiguraci a rozpracované `email_change` před nasazením.
  Jestli je veřejný nezávislý zápis možný, uzavřít jej ve stávající bráně
  při zachování změny hesla a ostatních podporovaných operací. Pokud
  se při implementaci prokáže podporovaný produktový tok změny adresy,
  zapnutí podmínit jeho přechodem na tentýž guard a atomickým přepnutím
  Auth i profilu. Ruční opravy zůstávají chráněným provozním úkonem.
- Ověřit staré konfliktní účty, dosavadní `+N` a kód s reálným
  šestimístným heslem. Ověřit, že dva souběžné zápisy stejné dvojice
  v jedné organizaci vytvoří maximálně jeden základní účet, zatímco
  jiná organizace může použít stejnou adresu. Ověřit, že historické
  objednávky, role a členství zůstávají vázané na původní UUID.

Nahradit ad hoc rozhodování o identitě v loginu, resetu, registraci,
Google, kódech a branách pro založení. Přesná porovnání v kontaktech,
vyhledávání už zadaného UUID, ve výběru adresy pro odeslání a v obchodních
záznamech mají vlastní význam. Při kontrole diffu dohledat
`email_readonly` v dotčených cestách a u každé zbývající shody doložit
její význam. Vyhledáním implementace odstraňování teček a rozhodování o
doméně potvrdit jediného vlastníka v SQL. Stávající kontrakt GoTrue,
adresy v profilech, Auth identity, objednávky a historické migrace se
uchovají. Změny současných SQL funkcí zapsat do nové migrace i kanonického
zdroje včetně příslušných ACL a source parity kontraktů.

## Pořadí migrace a provozní podmínky

- Migrace `20261208110000_sign_in_email_rule_key.sql` připraví klíč a povolenou
  doménu. Pro žádnou organizaci nevytváří zapnuté pravidlo.
- Na velké databázi po první migraci vytvořit tři indexy se stejnou definicí
  jako v `20261208110100_sign_in_email_consumers.sql` pomocí
  `CREATE INDEX CONCURRENTLY`, každý mimo transakční blok. Před pokračováním
  ověřit správnou definici a `pg_index.indisvalid` všech tří indexů. Neplatný
  index obnovit před spuštěním druhé migrace. Druhá migrace umí indexy
  vytvořit sama a používá třísekundový `lock_timeout` pro získání zámků.
- Po druhé migraci nasadit Edge konzumenty a Auth bránu. Konfigurace GoTrue
  vynucuje zákaz přímého signupu. Brána odmítá změnu e-mailu a její dokončení
  přes veřejné Auth API. Před aktivací ověřit živý ingress, nastavení
  případných nativních poskytovatelů GoTrue a rozpracované změny adres.
- Flutter, web i CLI už posílají stejný password grant. Flutter potřebuje
  aktuální aplikaci pro serverový náhled nových CSV importů. Starší zápis CSV
  pod aktivním pravidlem odmítne obsazený alias a ochrání existující účet.
- Změnu `sign_in_email_domain_rules.enabled` provádět pod stávajícím
  transakčním zámkem organizace. Změnu
  `sign_in_email_rule_domains.enabled_by_default` provádět v krátké transakci
  se zámkem `public.organizations` v režimu SHARE proti souběžnému založení
  organizace a se stejnými transakčními zámky všech existujících organizací,
  získanými vzestupně podle ID. Pokud je některý zámek obsazený, transakci
  vrátit a později zopakovat. Vypnutí výchozího stavu obnoví přesný režim
  pro organizace bez výjimky. Nové organizace výchozí stav zdědí automaticky.
- Pro opakovanou veřejnou registraci zůstává původní klíč doručovacího příkazu.
  Přesný opakovaný požadavek ani alias nevytvoří nový účet nebo e-mail.
  Klient dostane stávající aplikační kód 409 a přejde k přihlášení.
- Automatický import ponechává novým účtům, které mohou používat Gmail aliasy,
  náhodné heslo vytvořené importérem. U historických účtů s univerzálním heslem
  brána a Google zachovají přesné přihlášení. Přihlášení heslem přes alias
  se zpřístupní po změně hesla. Obnova a samostatný přihlašovací kód fungují
  i u těchto účtů.

## Ověření a zapnutí

1. Na izolované DB aplikovat baseline a aktuální migrace podle
   `automation/bootstrap_local_db.sh` a postupu v `CONTRIBUTING.md`.
   Spustit cíleně přes `web_client/scripts/run_db_tests.js` nový test
   pravidla a existující testy registrace, Google, abuse, kódů a autority
   přístupu. Ověřit nenulový počet vybraných testů. Rozšířit Deno kontrakty
   a Google SQL integraci o alias, chybné heslo a MFA. Rozšířit
   `automation/hetzner-supabase/auth-ingress/check-caddy.py` pro kanonickou
   trasu a lokální GoTrue integraci pro přihlášení, chyby a rate limit.
   Jednu izolovanou testovací sadu použít pro Flutter/web/CLI i registraci,
   reset a Google. V téže sadě zapnout testovací doménové pravidlo
   a doložit, že konzumenti fungují beze změny kódu. Flutter spouštět
   jednotlivě s `--concurrency=1`. Před případnou
   publikací spustit dotčené kanonické lane přes `automation/test_ci.sh`
   podle výběru aktuální báze.
2. Po samostatné autorizaci nasadit SQL s vypnutou politikou, pak
   konzumenty v Edge a verzi Auth brány. Zkontrolovat skutečnou
   produkční trasu podle kanonického backendu. Jestli renderovaný
   ingress ještě neběží, je jeho ověřené nasazení samostatná provozní
   podmínka před zapnutím. Změna kvůli loginu nevyžaduje vydání klientů.
   Dodržet kanonický backend workflow včetně pravidel restartu Edge
   a release gate přesného SHA, kde je vyžadována.
   Před zapnutím pro vybranou organizaci provést agregovanou inventuru
   nejednoznačných skupin a nesouladů profilu s Auth. Výtěžek nesmí
   obsahovat adresy, tokeny ani hesla. Záznam pravidla povolit pouze pro
   pro `gmail.com` jako výchozí stav ve všech současných i nových organizacích, následně ověřit na kontrolních
   účtech stejné UUID pro obě varianty, code/reset a Google s MFA.
   Změny konfigurace koordinovat se zámkem příslušné organizace. Prověřit,
   zda je na pilotní akci zapnutý autoimport, který podle
   `process_occasion_auto_import.sql` přiřazuje nově importovaným účtům
   společné heslo. Pokud takové účty existují, vyřešit jejich způsob
   přihlášení před rozšířením aliasového přístupu.
3. Sledovat agregované výsledky shod a zamítnutí bez osobních údajů.
   Návrat spočívá ve vypnutí pravidla. Už vydané legitimní relace se
   tím samy neukončí a jejich případné odvolání má vlastní postup.
   Samostatné opravy existujících účtů vyžadují důkaz vlastnictví,
   kontrolu rolí a autorizaci konkrétních změn.
4. Pro Antonínův incident ověřit URL a organizaci, UUID aktuálního účtu
   a členství/roli k dané akci před jakoukoli změnou. Pokud stejné UUID
   nemá oprávnění, řešení patří do běžného procesu správy přístupů.
   Samotný úspěch Gmail aliasu nelze považovat za ověření incidentu.

Implementace je hotová, když obě varianty projdou výše uvedenými cestami ke
stejnému UUID, konfliktní účty se nezamění, registrace nemůže vytvořit
další základní účet, tvorba klíče i pravidlo výběru mají jedinou
implementaci a vypnutí pravidla vrátí přesné porovnávání pro každý nový
lookup.
Produkční stav a výsledek Antonínova případu vykázat samostatně podle
skutečného ověření.

## Lokální ověření

- Čistá báze `14c91f30a`, izolovaná databáze s baseline a oběma migracemi.
  Všech 12 cílených SQL testů prošlo. Nad 20 000 testovacími účty plánovač
  použil všechny tři nové indexy. Ověření zahrnulo i `ANALYZE auth.users`.
- Prošlo 56 testů Flutteru, 7 Deno testů pro registraci a výměnu kódu,
  10 webových testů a testy Go Auth brány s detektorem datových závodů.
- Širší kontrola našla pět selhání reprodukovaných na nezměněném `main`.
  Jde o SQL testy `documents_bank`, `no_triggers`, `companion_contract`,
  `password_reset_token_expiry` a test historie plateb v
  `canonical_operation_sources.test.mjs`.
- Inventura zapisovačů vyhodnotila všechny kandidáty. Ve zdrojích klientů
  nepoužívá žádný podporovaný tok GoTrue změnu přihlašovacího e-mailu nebo
  přímou registraci. Historické přesné vazby zůstávají v importu a při
  správě přístupu. Přímý zápis companion používá syntetickou příponu
  za doménou, která nevstupuje do porovnávání Gmail aliasů.
- Na stejné izolované sadě prošel skutečný password grant přes Caddy, Auth
  bránu, Envoy a GoTrue. Oba zápisy vrátily stejné UUID v Supabase Dart,
  Supabase JS a CLI. Souběžná registrace vytvořila jediný účet. Souběžné
  žádosti o reset sdílely jednu zprávu a první token šlo spotřebovat.
  Lokální Google handoff vyžadoval správné heslo a TOTP. GoTrue hook odmítl
  jedenáctý pokus se společným limitem pro obě varianty.
