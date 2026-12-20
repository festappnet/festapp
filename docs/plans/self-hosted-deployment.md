# Nasazení Festappu na vlastní server

Cílem je instalace jedné nezávislé webové instance na čistý Linux jedním
příkazem. Pro veřejný provoz správce připraví server, DNS pro vlastní doménu
a údaje k obnovení účtu. Instalátor vytvoří první organizaci, zobrazí adresu
pro bezpečné dokončení založení správce a ověří funkčnost instalace. Platby
a další integrace se zapínají jednotlivě podle potřeb provozovatele.

## Etapy a podmínky dokončení

| Etapa | Co dodat | Jak ověřit |
|---|---|---|
| 1. Spustit backend od nuly | [Lokální Compose profil](../setup/self_hosted_preview.md) pro PostgreSQL, Auth, REST a HTTP bránu. Používá kanonický baseline a migrace, vlastní přihlašovací údaje a ukázkovou organizaci. | Na prázdném Docker projektu se načte veřejný katalog a formulář. Přihlášený správce má přístup k přehledu jednotky, anonymní volání jej nemá. Po zastavení a novém startu zůstává stejná identita a data. |
| 2. Připravit instalaci bez historických tenantů | Vedle produkčních migračních skriptů zavést instalační profil pro prázdnou databázi. Převzít kanonické schéma a obecná referenční data. Historické migrace dat konkrétních tenantů řídit podle jejich účelu a ověřit shodu výsledného schématu a oprávnění. Připravit jednorázové založení správce a oddělit ukázková data do výslovného demo režimu. | Čistý Linux bez produkčního dumpu, přístupů nebo názvů tenantů. Opakované spuštění neduplikuje organizaci ani správce. Upgrade předchozí verze zachová účty, objednávky a oprávnění. |
| 3. Zabalit celý webový provoz | Vydávat verzované obrazy pro web, bránu a Edge Functions společně s balíčkem schématu. Podporovat nastavení instance a veřejné adresy při instalaci. Web obsloužit z vlastního hostu a zavést TLS pro vlastní doménu. Pro soubory použít stejný aplikační kontrakt s ověřeným S3-kompatibilním úložištěm. Pro e-mail použít stávající frontu a přenos nastavit jako volitelný adaptér. Ověřit, které části Client Sync lze bezpečně provozovat bez cloudového vydavatele. | V prohlížeči projít přihlášení správce, založení akce, nahrání obrázku, zveřejnění formuláře a bezplatnou objednávku. Ověřit vytvoření vstupenky, načtení po restartu a to, že síťové požadavky míří jen na služby této instance. |
| 4. Vydat instalátor a ověřit obnovu | Jeden verzovaný vstup pro instalaci, stav a upgrade. Trvalé svazky, oddělené zálohy databáze a souborů, bezpečné uložení klíčů, omezené porty a jasný postup při neúspěšném upgradu. Přidat test čisté instalace, upgradu a obnovy do CI nebo vydávacího procesu. | Na dočasném Linux serveru doložit instalaci jedním příkazem, platné TLS, opakovaný běh, upgrade, obnovu na druhém čistém cíli a kontrolu veřejně přístupných portů. Zaznamenat zdroj, verzi a výsledky. Dočasný server a související prostředky po testu odstranit. |

## Závislosti současného nasazení

- [Produkční instalace backendu](../setup/server_deployment.md) používá
  konkrétní host a důkazy z původní migrace. Lokální profil dnes používá
  testovací referenční tenanty, které potřebují některé historické migrace.
  Čistá instalace pro provoz musí tento rozdíl vyřešit před publikací.
- Cloudflare Pages dnes servíruje web i jeho aplikační routy. Přenositelná
  distribuce musí zachovat routování formulářů a objednávek, hlavičky, cache,
  aktivační dokument a bootstrap klienta. Mobilní aplikace a správa jejich
  vlastních vydání zůstávají samostatným cílem.
- [Image Worker](../backend/image_worker.md) je rozhraní pro obrázky a fonty.
  Při přenosu je potřeba zachovat autorizaci soukromých souborů, zpracování
  obrázků a podepsané URL. Záměna úložiště sama tuto kompatibilitu neprokazuje.
- [E-mail](../setup/aws_ses.md), [BankSync](../setup/bank_import.md),
  Google OAuth, push, platby, Wallet a analytika mají vlastní účty a vstupy.
  Základní instalace musí jasně vracet stav nepřipojených integrací. Po zapnutí
  se každá ověří vlastním testem v sandboxu nebo na schváleném cíli.

## Ověření první etapy

20. prosince 2026 jsme na macOS s Colimou a Docker Compose 5.5.0 spustili
`up` nad novým svazkem a databází PostgreSQL 17.6 ze zdrojového základu
`edb7942f8`. Prošly HTTP kontroly katalogu, registračního formuláře,
přihlášení a oprávnění k přehledu jednotky. Po `down` a druhém `up`
znovu prošly se stejnou identitou a daty. Na hostiteli byly publikovány jen
dva porty na loopbacku. Po `purge` byla ověřena absence kontejnerů, sítě,
svazku i souboru s přihlašovacími údaji.

## Dockerová distribuce a obnova

Nezávislý profil startuje nad schématem a referenčními daty bez historických
organizačních řádků. Obraz webu čte pouze veřejnou konfiguraci z vlastní
instance. Běžné založení vytvoří jednu organizaci a správce, data pro ukázku
vyžadují výslovný režim `--demo`.

Na lokální čisté instalaci prošlo přihlášení v prohlížeči a zobrazení
registračního formuláře. Prošel také běh upgradu na aktuální sadě migrací,
šifrovaná záloha a start obnovy ve druhých Docker svazcích. Obnovená instance
vrátila stejnou identitu správce a stejná ukázková data. Postup a vstupy
jsou v [instalačním návodu](../setup/self_hosted_preview.md).

[Instalace závislých služeb](../setup/self_hosted_services.md) rozepisuje
DNS a TLS, jednotlivé části Cloudflaru, AWS SES, další poskytovatele,
jejich oprávnění a podmínky ověření. Provoz těchto služeb se potvrzuje na účtech
a doménách zvolené instance.

Ověření webové sestavy navíc zahrnulo přihlášení do Flutter administrace
a založení ukázkové akce v prohlížeči. Anonymní objednávka s nulovou cenou
uložila vstupenku a oprávněný pořadatel stáhl PDF přes samostatný Edge kontejner.
Upgrade z databáze založené na `954633233` prokazatelně doplnil migraci
`20261220190000`; původní objednávka i opakované volání zůstaly funkční.
Oba webové klienty lze přenést jedním Dockerovým obrazem. Amazon SES,
Cloudflare, nahrávání obrázků a veřejné TLS vyžadují vlastní prostředky
a samostatné provozní ověření.

## Zkouška nasazení přes HTTPS

20. prosince 2026 jsme obrazy verze `0.20.785+1391` spustili nad novým
Docker svazkem a připojili samostatnou Caddy proxy pro
`festapp.deployment.test`. Test ověřil certifikát vůči dočasné CA,
přesměrování z HTTP, verzi a trasu Flutter administrace, přihlášení,
bezplatnou objednávku i stažení PDF přes HTTPS. Stejná objednávka a vstupenka
zůstaly dostupné po restartu. Proxy neposkytla administrátorské Auth API
ani e-mailového workera. Test vytvořil i uklidil prostředí příkazem
[popsaným v instalačním návodu](../setup/self_hosted_preview.md#rehearse-the-docker-release-over-https).

Oddělená e-mailová zkouška ve vlastní databázi ověřila PDF, inline QR i jejich
kombinaci přes kanonickou frontu s lokální náhradou SES. Každý režim prošel
přípravou a dokončením a storno zablokovalo připravenou zprávu. Prošel také
související test stavu `unknown` a ochrany před opakovaným odesláním.
[Požadavky na alternativní transport](../setup/email_transport.md) platí pro
budoucí integraci přes API nebo SMTP.

## Veřejný pilot a úklid

20. prosince 2026 proběhl pilot verze `0.20.785+1391` přes veřejnou HTTPS
adresu Cloudflare Quick Tunnel. Na lokálním Docker hostu vznikla čistá
instance se syntetickými daty. Ověřili jsme správnou verzi, katalog a formulář,
trasu administrace, přihlášení správce, bezplatnou objednávku i stažení PDF.
Po zastavení konektoru přestala veřejná adresa obsluhovat aplikaci.
Kontrola Dockeru potvrdila odstranění dočasných kontejnerů, sítí a svazků.

Pilot používá [jeden příkaz pro start, kontrolu a úklid](../setup/self_hosted_preview.md#run-a-disposable-public-pilot).
V DNS byl jako kandidát ověřen `pilot-selfhosted.festapp.net`, který v době
kontroly neměl záznam. Tento běh nepoužil vlastní doménu, nový Hetzner server
ani živé doručování e-mailu. Pro samostatný server je potřeba přístup do
explicitně určeného Hetzner projektu a právo vytvořit a odstranit nový
DNS záznam.
